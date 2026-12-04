//! An addon whose signatures depend on C: a `b.addTranslateC` module and a
//! C macro added to `addon.module` after `addAddon` (build/dev.zig). Its
//! declarations must be generated with them (1.23; before, typegen
//! compiled a copy of the root module without them and failed).

const napi = @import("napi");
const c = @import("c");

/// The answer, from a C macro of the translated header.
pub const ANSWER: c_int = c.ANSWER;

/// Doubles `x` in C (answer.c, compiled into the addon).
pub fn twice(x: c.answer_t) c.answer_t {
    return c.twice(x);
}

/// How many bits `answer_t` has, as `-DANSWER_BITS` set it.
pub fn bits() u32 {
    return @bitSizeOf(c.answer_t);
}

comptime {
    napi.module(@This());
}
