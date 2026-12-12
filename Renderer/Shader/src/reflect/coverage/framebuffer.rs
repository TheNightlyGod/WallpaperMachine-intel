//! Lower a proven same-pixel texel load or normalized sample to a Metal colour input. The original module and its bindings remain the reference program.

use super::*;
use crate::reflection::{FramebufferFetch, active_slot_for_texture};

fn is_unit_scale_vec2(f: &naga::Function, expr: Handle<Expression>) -> bool {
    match &f.expressions[expr] {
        Expression::Splat { size: VectorSize::Bi, value } => {
            matches!(f.expressions[*value], Expression::Literal(Literal::F32(1.0)))
        }
        Expression::Compose { components, .. } => {
            components.len() == 2
                && components
                    .iter()
                    .all(|c| matches!(f.expressions[*c], Expression::Literal(Literal::F32(1.0))))
        }
        _ => false,
    }
}

fn xy_swizzle_source(f: &naga::Function, expr: Handle<Expression>) -> Option<Handle<Expression>> {
    let Expression::Swizzle { size: VectorSize::Bi, vector, pattern } = f.expressions[expr] else {
        return None;
    };
    (pattern[..2] == [naga::SwizzleComponent::X, naga::SwizzleComponent::Y]).then_some(vector)
}

fn own_texel(prover: &Prover, func: Func, coordinate: Handle<Expression>) -> Option<()> {
    let (func, coordinate) = prover.resolve(func, coordinate, 0)?;
    let Expression::As {
        expr,
        kind: ScalarKind::Sint | ScalarKind::Uint,
        convert: Some(4),
    } = prover.function(func).expressions[coordinate]
    else {
        return None;
    };
    let (func, mut xy) = prover.resolve(func, expr, 0)?;
    let f = prover.function(func);
    if let Expression::Binary { op: BinaryOperator::Multiply, left, right } = f.expressions[xy] {
        // texLoad2D(image, position.xy, vec2(1,1)) multiplies by its texel scale.
        if !is_unit_scale_vec2(f, right) {
            return None;
        }
        xy = left;
    }
    position_xy(prover, func, xy)
}

fn position_xy(prover: &Prover, func: Func, xy: Handle<Expression>) -> Option<()> {
    let (func, xy) = prover.resolve(func, xy, 0)?;
    let vector = xy_swizzle_source(prover.function(func), xy)?;
    let (Func::Entry, position) = prover.resolve(func, vector, 0)? else {
        return None;
    };
    let Expression::FunctionArgument(argument) = prover.entry.function.expressions[position] else {
        return None;
    };
    matches!(
        prover.entry.function.arguments[argument as usize].binding,
        Some(Binding::BuiltIn(BuiltIn::Position { .. }))
    )
    .then_some(())
}

fn extent_pair(f: &naga::Function, expr: Handle<Expression>) -> Option<[Handle<Expression>; 2]> {
    match &f.expressions[expr] {
        Expression::Compose { components, .. } => <[Handle<Expression>; 2]>::try_from(components.as_slice()).ok(),
        Expression::Splat { size: VectorSize::Bi, value } => Some([*value; 2]),
        _ => None,
    }
}

fn extent_axis(f: &naga::Function, expr: Handle<Expression>) -> Option<u32> {
    let Expression::Literal(Literal::F32(v)) = f.expressions[expr] else {
        return None;
    };
    let n = v as u32;
    if !n.is_power_of_two() || n > 16384 {
        return None;
    }
    (n as f32 == v).then_some(n)
}

// A pixel centre and the result of scaling it by a reciprocal power of two are both
// exactly representable in float throughout Metal's 2D texture size range.
fn normalized_extent(prover: &Prover, func: Func, coordinate: Handle<Expression>) -> Option<[u32; 2]> {
    let (func, uv) = prover.resolve(func, coordinate, 0)?;
    let f = prover.function(func);
    let Expression::Binary { op: BinaryOperator::Divide, left, right } = f.expressions[uv] else {
        return None;
    };
    position_xy(prover, func, left)?;
    let axes = extent_pair(f, right)?;
    Some([extent_axis(f, axes[0])?, extent_axis(f, axes[1])?])
}

// Screen UV comes from a centre-perspective varying carrying (clip.x, -clip.y, clip.w).
// Link by location after proving the vertex writes and the fragment arithmetic independently.
fn centre_location(binding: &Option<Binding>) -> Option<u32> {
    match binding {
        Some(Binding::Location {
            location,
            interpolation: Some(naga::Interpolation::Perspective),
            sampling: None | Some(naga::Sampling::Center),
            ..
        }) => Some(*location),
        _ => None,
    }
}

fn is_half(f: &naga::Function, h: Handle<Expression>) -> bool {
    matches!(f.expressions[h], Expression::Literal(Literal::F32(0.5)))
}

fn is_half2(f: &naga::Function, h: Handle<Expression>) -> bool {
    match &f.expressions[h] {
        Expression::Splat {
            size: VectorSize::Bi,
            value,
        } => is_half(f, *value),
        Expression::Compose { components, .. } => components.len() == 2 && components.iter().all(|v| is_half(f, *v)),
        _ => false,
    }
}

fn strip_half_scale_bias(f: &naga::Function, uv: Handle<Expression>) -> Option<Handle<Expression>> {
    let Expression::Binary {
        op: BinaryOperator::Add,
        left,
        right,
    } = f.expressions[uv]
    else {
        return None;
    };
    if !is_half2(f, right) {
        return None;
    }
    let Expression::Binary {
        op: BinaryOperator::Multiply,
        left,
        right,
    } = f.expressions[left]
    else {
        return None;
    };
    if !is_half(f, right) && !is_half2(f, right) {
        return None;
    }
    Some(left)
}

fn xy_divided_by_z(f: &naga::Function, expr: Handle<Expression>) -> Option<(Handle<Expression>, Handle<Expression>)> {
    let Expression::Binary { op: BinaryOperator::Divide, left, right } = f.expressions[expr] else {
        return None;
    };
    let vector = xy_swizzle_source(f, left)?;
    let denominator = match f.expressions[right] {
        Expression::Splat { size: VectorSize::Bi, value } => value,
        _ => right,
    };
    let Expression::AccessIndex { base, index: 2 } = f.expressions[denominator] else {
        return None;
    };
    Some((vector, base))
}

fn projected_uv(p: &Prover, func: Func, uv: Handle<Expression>) -> Option<u32> {
    let (func, uv) = p.resolve(func, uv, 0)?;
    let f = p.function(func);
    let quotient = strip_half_scale_bias(f, uv)?;
    let (vector, base) = xy_divided_by_z(f, quotient)?;
    let (Func::Entry, varying) = p.resolve(func, vector, 0)? else {
        return None;
    };
    if p.resolve(func, base, 0)? != (Func::Entry, varying) {
        return None;
    }
    let Expression::FunctionArgument(i) = p.entry.function.expressions[varying] else {
        return None;
    };
    centre_location(&p.entry.function.arguments[i as usize].binding)
}

struct OrderedWrites {
    func: Func,
    var: super::Var,
    first: usize,
    last: usize,
    vector: Handle<Expression>,
}

fn negated_y_load(body: &naga::Function, value: Handle<Expression>) -> Option<(Handle<Expression>, Handle<Expression>)> {
    let Expression::Unary { op: naga::UnaryOperator::Negate, expr } = body.expressions[value] else {
        return None;
    };
    let Expression::AccessIndex { base, index: 1 } = body.expressions[expr] else {
        return None;
    };
    let Expression::Load { pointer } = body.expressions[base] else {
        return None;
    };
    Some((base, pointer))
}

fn flips_stored_y(p: &Prover, writes: &OrderedWrites) -> bool {
    let body = p.function(writes.func);
    let Statement::Store { pointer, value } = body.body[writes.last] else {
        return false;
    };
    let Expression::AccessIndex { base, index: 1 } = body.expressions[pointer] else {
        return false;
    };
    if p.variable(writes.func, base) != Some(writes.var) {
        return false;
    }
    let Some((loaded, load_ptr)) = negated_y_load(body, value) else {
        return false;
    };
    if p.variable(writes.func, load_ptr) != Some(writes.var) {
        return false;
    }
    p.emitted_at(writes.func, loaded)
        .is_some_and(|at| at > writes.first && at <= writes.last)
}

fn two_top_writes(p: &Prover, value: Handle<Expression>) -> Option<OrderedWrites> {
    let Expression::Load { pointer } = p.entry.function.expressions[value] else {
        return None;
    };
    let var = p.variable(Func::Entry, pointer)?;
    let [set, flip] = p.writes.get(&var).map(Vec::as_slice)? else {
        return None;
    };
    let (Some(first), Some(last), Some(vector)) = (set.top, flip.top, set.whole_value) else {
        return None;
    };
    if set.func != flip.func || first >= last {
        return None;
    }
    Some(OrderedWrites { func: set.func, var, first, last, vector })
}

fn ordered_projected_writes(p: &Prover, value: Handle<Expression>) -> Option<OrderedWrites> {
    let writes = two_top_writes(p, value)?;
    let Func::Function(writer) = writes.func else { return None };
    let (Func::Entry, call) = p.single_call(writer)? else {
        return None;
    };
    if !p.reached(writes.func, writes.last) || call >= p.emitted_at(Func::Entry, value)? {
        return None;
    }
    Some(writes)
}

fn projected_output_location(
    p: &Prover,
    member: &naga::StructMember,
    value: Handle<Expression>,
    final_clip: (Func, Handle<Expression>),
) -> Option<u32> {
    let loc = centre_location(&member.binding)?;
    let writes = ordered_projected_writes(p, value)?;
    let Expression::Swizzle { size: VectorSize::Tri, vector, pattern } = p.function(writes.func).expressions[writes.vector]
    else {
        return None;
    };
    use naga::SwizzleComponent::{W, X, Y};
    if pattern[..3] != [X, Y, W] || p.resolve(writes.func, vector, 0) != Some(final_clip) {
        return None;
    }
    flips_stored_y(p, &writes).then_some(loc)
}

fn entry_struct_return<'a>(p: &'a Prover<'a>) -> Option<(&'a [naga::StructMember], &'a [Handle<Expression>])> {
    let f = &p.entry.function;
    let TypeInner::Struct { members, .. } = &p.module.types[f.result.as_ref()?.ty].inner else {
        return None;
    };
    let [(Some(at), Some(result))] = p.entry_returns.as_slice() else {
        return None;
    };
    if *at + 1 != f.body.len() {
        return None;
    }
    let Expression::Compose { components, .. } = &f.expressions[*result] else {
        return None;
    };
    Some((members, components))
}

fn projected_outputs_for_prover(p: &Prover) -> Option<Vec<u32>> {
    let (members, components) = entry_struct_return(p)?;
    let pos = members
        .iter()
        .position(|m| matches!(m.binding, Some(Binding::BuiltIn(BuiltIn::Position { .. }))))?;
    let final_clip = p.resolve(Func::Entry, components[pos], 0)?;
    Some(
        members
            .iter()
            .zip(components)
            .filter_map(|(member, value)| projected_output_location(p, member, *value, final_clip))
            .collect(),
    )
}

pub(crate) fn projected_outputs(module: &Module, entry: usize) -> Vec<u32> {
    let names = InputNames::none();
    Prover::new(module, entry, &names, None)
        .and_then(|p| projected_outputs_for_prover(&p))
        .unwrap_or_default()
}

type FetchProof = Option<(Option<[u32; 2]>, Option<u32>)>;

fn verify_interpolated_sample(prover: &Prover, func: Func, handle: Handle<Expression>, coordinate: Handle<Expression>) -> Option<()> {
    let (cf, h) = prover.resolve(func, coordinate, 0)?;
    let h = match prover.function(cf).expressions[h] {
        Expression::Swizzle { vector, .. } => vector,
        _ => h,
    };
    let (Func::Entry, h) = prover.resolve(cf, h, 0)? else {
        return None;
    };
    let Expression::FunctionArgument(i) = prover.entry.function.expressions[h] else {
        return None;
    };
    centre_location(&prover.entry.function.arguments[i as usize].binding)?;
    // Divergent control or a preceding discard can change implicit LOD in helper lanes.
    let at = prover.emitted_at(func, handle)?;
    if !prover.reached(func, at) {
        return None;
    }
    if let Func::Function(h) = func
        && !matches!(prover.single_call(h), Some((Func::Entry, _)))
    {
        return None;
    }
    Some(())
}

struct SampleCall {
    handle: Handle<Expression>,
    image: Handle<Expression>,
    sampler: Handle<Expression>,
    coordinate: Handle<Expression>,
}

struct FetchCandidate {
    image: Handle<GlobalVariable>,
    slot: u8,
    extent: Option<[u32; 2]>,
    projected: Option<u32>,
}

struct FetchCtx<'a> {
    module: &'a Module,
    prover: &'a Prover<'a>,
    func: Func,
    f: &'a naga::Function,
}

fn classify_sample(ctx: &FetchCtx<'_>, call: SampleCall) -> Option<(Handle<GlobalVariable>, FetchProof)> {
    let Expression::GlobalVariable(tex) = ctx.f.expressions[call.image] else {
        return None;
    };
    let Expression::GlobalVariable(samp) = ctx.f.expressions[call.sampler] else {
        return None;
    };
    if ctx.module.global_variables[samp].name.as_deref()?
        != crate::names::sampler_name(ctx.module.global_variables[tex].name.as_deref()?)
    {
        return None;
    }
    let fact = normalized_extent(ctx.prover, ctx.func, call.coordinate)
        .map(|e| (Some(e), None))
        .or_else(|| projected_uv(ctx.prover, ctx.func, call.coordinate).map(|l| (None, Some(l))));
    if fact.is_none() {
        verify_interpolated_sample(ctx.prover, ctx.func, call.handle, call.coordinate)?;
    }
    Some((tex, fact))
}

fn classify_image_expr(
    ctx: &FetchCtx<'_>,
    handle: Handle<Expression>,
    expr: &Expression,
) -> Option<Option<(Handle<GlobalVariable>, FetchProof)>> {
    match *expr {
        Expression::ImageLoad {
            image,
            coordinate,
            array_index: None,
            sample: None,
            level: Some(level),
        } if matches!(
            ctx.f.expressions[level],
            Expression::Literal(Literal::I32(0) | Literal::U32(0))
        ) =>
        {
            let Expression::GlobalVariable(tex) = ctx.f.expressions[image] else {
                return None;
            };
            Some(Some((tex, own_texel(ctx.prover, ctx.func, coordinate).map(|()| (None, None)))))
        }
        Expression::ImageSample {
            image,
            sampler,
            coordinate,
            gather: None,
            array_index: None,
            offset: None,
            depth_ref: None,
            level: naga::SampleLevel::Auto,
            clamp_to_edge: false,
        } => classify_sample(ctx, SampleCall { handle, image, sampler, coordinate }).map(Some),
        Expression::Derivative { .. } | Expression::ImageLoad { .. } | Expression::ImageSample { .. } => None,
        _ => Some(None),
    }
}

fn is_single_sample_2d_float_image(inner: &TypeInner) -> bool {
    matches!(
        inner,
        TypeInner::Image {
            dim: naga::ImageDimension::D2,
            arrayed: false,
            class: naga::ImageClass::Sampled {
                kind: ScalarKind::Float,
                multi: false
            }
        }
    )
}

fn find_fetch_candidate(module: &Module, entry: usize) -> Option<FetchCandidate> {
    let names = InputNames::none();
    let prover = Prover::new(module, entry, &names, None)?;
    let mut candidates: std::collections::BTreeMap<Handle<GlobalVariable>, FetchProof> =
        std::collections::BTreeMap::new();
    let functions = std::iter::once((Func::Entry, &module.entry_points[entry].function))
        .chain(module.functions.iter().map(|(h, f)| (Func::Function(h), f)));
    // An independent material lookup is allowed when its coordinate comes directly
    // from an interpolant. No lookup may take derivatives of the fetched colour.
    for (func, f) in functions {
        let ctx = FetchCtx { module, prover: &prover, func, f };
        for (handle, expr) in f.expressions.iter() {
            let Some((image, proof)) = classify_image_expr(&ctx, handle, expr)? else {
                continue;
            };
            let saved = candidates.entry(image).or_insert(proof);
            if *saved != proof {
                *saved = None;
            }
        }
    }
    let (image, (extent, projected)) = candidates.into_iter().find_map(|(i, p)| p.map(|p| (i, p)))?;
    let var = &module.global_variables[image];
    let slot = active_slot_for_texture(var.name.as_deref()?).ok()??;
    is_single_sample_2d_float_image(&module.types[var.ty].inner)
        .then_some(FetchCandidate { image, slot, extent, projected })
}

fn insert_tile_color_var(variant: &mut Module) -> Handle<GlobalVariable> {
    let ty = variant.types.insert(
        naga::Type {
            name: None,
            inner: TypeInner::Vector {
                size: VectorSize::Quad,
                scalar: naga::Scalar::F32,
            },
        },
        naga::Span::UNDEFINED,
    );
    variant.global_variables.append(
        GlobalVariable {
            name: Some("wmTileColor".into()),
            space: AddressSpace::Private,
            binding: None,
            ty,
            init: None,
            memory_decorations: Default::default(),
        },
        naga::Span::UNDEFINED,
    )
}

fn replace_image_in_function(
    f: &mut naga::Function,
    image: Handle<GlobalVariable>,
    colour: Handle<GlobalVariable>,
) {
    for (_, e) in f.expressions.iter_mut() {
        if matches!(e, Expression::GlobalVariable(g) if *g == image) {
            *e = Expression::GlobalVariable(colour);
        }
    }
    // A query or an indirect use left over after replacing the proven reads
    // becomes ill-typed and fails validation below.
    let loads: Vec<_> = f
        .expressions
        .iter()
        .filter_map(|(handle, expression)| {
            let target = match *expression {
                Expression::ImageLoad { image, .. } | Expression::ImageSample { image, .. } => image,
                _ => return None,
            };
            matches!(f.expressions[target], Expression::GlobalVariable(g) if g == colour).then_some((handle, target))
        })
        .collect();
    for (h, pointer) in loads {
        f.expressions[h] = Expression::Load { pointer };
    }
}

fn rewrite_image_reads_to_tile_color(module: &Module, entry: usize, image: Handle<GlobalVariable>) -> Module {
    let mut variant = module.clone();
    let colour = insert_tile_color_var(&mut variant);
    let functions = std::iter::once(&mut variant.entry_points[entry].function)
        .chain(variant.functions.iter_mut().map(|(_, f)| f));
    for f in functions {
        replace_image_in_function(f, image, colour);
    }
    variant
}

fn has_tile_name_collision(source: &str) -> bool {
    source
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .any(|name| name.starts_with("wmTileInput") || (name.starts_with("wmTileColor") && name != "wmTileColor"))
}

fn patch_tile_color_msl(entry_point: &str, mut source: String) -> Option<String> {
    let declaration = "metal::float4 wmTileColor = {};";
    if source.matches(declaration).count() != 1 || has_tile_name_collision(&source) {
        return None;
    }
    let start = source.find(&format!(" {entry_point}(\n"))?;
    let end = start + source[start..].find(") {")?;
    if !source[end..].contains(declaration) {
        return None;
    }
    source.replace_range(end..end, ", metal::float4 wmTileInput [[color(0)]]");
    Some(source.replacen(declaration, "metal::float4 wmTileColor = wmTileInput;", 1))
}

pub(crate) fn framebuffer_fetch(module: &Module, entry: usize) -> Option<FramebufferFetch> {
    let FetchCandidate { image, slot, extent, projected } = find_fetch_candidate(module, entry)?;
    let variant = rewrite_image_reads_to_tile_color(module, entry, image);
    // Naga passes the private colour from the entry to helpers. Only its MSL entry ABI
    // needs a spelling outside Naga's stage interface: receive the colour from attachment 0.
    let stage = crate::backend::translate_module(crate::request::StageKind::Fragment, variant, "")
        .ok()?
        .payload;
    let source = patch_tile_color_msl(&stage.entry_point, stage.msl_source)?;
    Some(FramebufferFetch {
        slot,
        extent,
        projected,
        source,
    })
}
