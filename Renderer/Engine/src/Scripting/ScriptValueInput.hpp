#pragma once

#include <quickjs.h>
#include <string>

namespace wallpaper
{
inline bool ReadJsText(JSContext* ctx, JSValueConst value, std::string& out) {
    size_t length = 0;
    const char* text = JS_ToCStringLen(ctx, &length, value);
    if (!text) {
        if (JS_HasException(ctx)) JS_FreeValue(ctx, JS_GetException(ctx));
        return false;
    }
    out.assign(text, length);
    JS_FreeCString(ctx, text);
    return true;
}

inline bool ReadJsNumber(JSContext* ctx, JSValueConst value, double& out) {
    if (JS_ToFloat64(ctx, &out, value) == 0) return true;
    if (JS_HasException(ctx)) JS_FreeValue(ctx, JS_GetException(ctx));
    out = 0.0;
    return false;
}
} // namespace wallpaper
