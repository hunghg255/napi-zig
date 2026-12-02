# Classes

A `pub` struct with fields (or an `init`) and at least one `pub fn` is
exported as a JS class. Examples on this page come from
[`examples/class`](https://github.com/hunghg255/napi-zig/tree/main/examples/class);
its tests check every behaviour shown.

## Constructor, methods, fields, finalizer

```zig
var live_counters = std.atomic.Value(i32).init(0);

/// A counter with a name. Structs with pub fns become JS classes.
pub const Counter = struct {
    /// Current value; readable and writable from JS.
    value: i64,
    step: i64 = 1,
    name: []u8,
    _allocator: std.mem.Allocator,

    pub fn init(start: i64, name: ?[]const u8) !Counter {
        const allocator = napi.allocator;
        _ = live_counters.fetchAdd(1, .monotonic);
        return .{
            .value = start,
            .name = try allocator.dupe(u8, name orelse "counter"),
            ._allocator = allocator,
        };
    }

    /// Called when the JS object is garbage collected.
    pub fn deinit(self: *Counter) void {
        self._allocator.free(self.name);
        _ = live_counters.fetchSub(1, .monotonic);
    }

    /// Adds `step` and returns the new value.
    pub fn inc(self: *Counter) i64 {
        self.value += self.step;
        return self.value;
    }

    pub fn describe(self: *const Counter, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}={d}", .{ self.name, self.value });
    }

    pub fn isGreater(self: *const Counter, other: *const Counter) bool {
        return self.value > other.value;
    }

    /// Static factory: returns a new JS instance.
    pub fn withStep(start: i64, step: i64) !Counter {
        var counter = try init(start, null);
        counter.step = step;
        return counter;
    }
};
```

```ts
/** A counter with a name. Structs with pub fns become JS classes. */
export declare class Counter {
  constructor(start: number | bigint, name?: string | null)
  /** Current value; readable and writable from JS. */
  value: number
  step: number
  readonly name: string
  /** Adds `step` and returns the new value. */
  inc(): number
  describe(): string
  isGreater(other: Counter): boolean
  /** Static factory: returns a new JS instance. */
  static withStep(start: number | bigint, step: number | bigint): Counter
}
```

| Zig | JS |
| --- | --- |
| `pub fn init(...) T` / `!T` | the constructor |
| `pub fn deinit(self: *T) void` (or `deinit(self, env: napi.Env)`) | finalizer, run when the object is garbage collected |
| `pub fn f(self: *T, ...)` / `*const T` / `T` | a method |
| `pub fn f(...)` without `self` | a static method; returning `T` makes a new instance |
| fields of plain types | read/write properties |
| fields of pointer-carrying types (`[]u8`, ...) | read-only properties |
| fields whose name starts with `_` | hidden |

```js
const counter = new addon.Counter(1, 'hits')
counter.inc()                         // 2
counter.describe()                    // 'hits=2'
counter.name = 'x'                    // TypeError: ... has only a getter
addon.Counter.withStep(0, 5).inc()    // 5
addon.Counter(1)                      // TypeError: ... cannot be invoked without 'new'
```

A parameter of type `*T` / `*const T` (where `T` is a class) accepts only
instances of that class (or a subclass): anything else is a `TypeError`
(`expected an instance of Animal`), never a bad pointer cast. A method that
returns `*T` - typically `return self;` - returns the existing JS object,
so calls chain:

```zig
/// Returns `this`, so calls can be chained.
pub fn warm(self: *Temperature, by: f64) *Temperature {
    self.celsius += by;
    return self;
}
```

### Classes without `init`

A class without `init` is constructed from an object of its fields:

```zig
/// A class without `init` is constructed from an object of its fields.
pub const Vec2 = struct {
    x: f64 = 0,
    y: f64 = 0,

    pub fn length(self: Vec2) f64 {
        return @sqrt(self.x * self.x + self.y * self.y);
    }
};
```

```js
new addon.Vec2({ x: 3, y: 4 }).length() // 5
```

## Computed and static properties

`napi_accessors` declares getters and setters; `napi_static_accessors` does
the same on the class itself. A missing `set` makes the property
read-only.

```zig
var temperature_precision = std.atomic.Value(u8).init(1);

/// Computed properties and returning an existing instance.
pub const Temperature = struct {
    celsius: f64,

    pub const napi_accessors = .{
        .fahrenheit = .{ .get = getFahrenheit, .set = setFahrenheit },
        .is_freezing = .{ .get = isFreezing },
    };

    /// Properties of the class itself: `Temperature.precision`.
    pub const napi_static_accessors = .{
        .precision = .{ .get = getPrecision, .set = setPrecision },
        .absolute_zero = .{ .get = absoluteZero },
    };

    fn getPrecision() u8 {
        return temperature_precision.load(.monotonic);
    }

    fn setPrecision(digits: u8) !void {
        if (digits > 6) return error.TooPrecise;
        temperature_precision.store(digits, .monotonic);
    }

    fn absoluteZero() f64 {
        return -273.15;
    }

    pub fn init(celsius: f64) Temperature {
        return .{ .celsius = celsius };
    }

    fn getFahrenheit(self: *const Temperature) f64 {
        return self.celsius * 9 / 5 + 32;
    }

    fn setFahrenheit(self: *Temperature, value: f64) !void {
        if (value < -459.67) return error.BelowAbsoluteZero;
        self.celsius = (value - 32) * 5 / 9;
    }

    fn isFreezing(self: Temperature) bool {
        return self.celsius <= 0;
    }
};
```

```ts
export declare class Temperature {
  constructor(celsius: number)
  static precision: number
  static readonly absoluteZero: number
  celsius: number
  fahrenheit: number
  readonly isFreezing: boolean
}
```

```js
const t = new addon.Temperature(20)
t.fahrenheit                     // 68
t.fahrenheit = -500              // Error: BelowAbsoluteZero
addon.Temperature.absoluteZero   // -273.15
```

## Per-member options (`napi_members`)

`napi_members` names a member by its Zig name (field, accessor, static
accessor or `pub fn`) and changes how it is defined: a symbol key, another
JS name, or its property attributes.

```zig
pub const Ticket = struct {
    id: u32,
    uses: u32 = 0,
    closed: bool = false,

    pub const napi_members = .{
        // `ticket.id = 2` throws in strict code: no setter.
        .id = .{ .writable = false },
        // Left out of `for...in` and the like.
        .uses = .{ .enumerable = false },
        // Object.prototype.toString.call(ticket) == '[object Ticket]'
        .tag = .{ .symbol = .to_string_tag },
        // +ticket, `${ticket}`
        .toPrimitive = .{ .symbol = .to_primitive },
        // `for (const n of ticket)`, `[...ticket]`
        .punches = .{ .symbol = .iterator },
        // Shared between addons and JS through the symbol registry.
        .owner = .{ .symbol_for = "napi-zig.example.owner" },
        // A method that cannot be reassigned, listed by `for...in`.
        .describe = .{ .writable = false, .enumerable = true },
        // Named differently in JS.
        .useOnce = .{ .name = "punch" },
        // `value instanceof Ticket`, decided here.
        .isTicket = .{ .symbol = .has_instance },
    };
    // ...
};
```

```js
const ticket = new addon.Ticket(7)
ticket.punch(); ticket.punch()
;[...ticket]                              // [1, 2]
Object.prototype.toString.call(ticket)   // '[object Ticket]'
+ticket                                  // 7
;({ id: 3 }) instanceof addon.Ticket      // true (custom Symbol.hasInstance)
```

Options: `.symbol` (a well-known symbol: `.iterator`, `.async_iterator`,
`.to_string_tag`, `.to_primitive`, `.has_instance`, `.dispose`, ...),
`.symbol_for = "key"`, `.name = "jsName"`, `.writable`, `.enumerable`,
`.configurable`. Fields and accessors default to enumerable and
configurable; methods to writable and configurable. Well-known symbol
members appear in the `.d.ts` as `[Symbol.iterator](): ...`; `Symbol.for`
keys cannot be written in TypeScript and are left out. An unknown member or
option is a compile error.

## Inheritance by composition

Zig has no inheritance, so a derived class *embeds* its base: exactly one
field of the base type, plus `napi_extends`.

```zig
pub const Animal = struct {
    name: []u8,
    legs: u32,

    pub fn init(name: []const u8, legs: u32) !Animal {
        return .{ .name = try napi.allocator.dupe(u8, name), .legs = legs };
    }

    pub fn deinit(self: *Animal) void {
        napi.allocator.free(self.name);
    }

    pub fn describe(self: *const Animal, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s} has {d} legs", .{ self.name, self.legs });
    }

    pub fn kingdom() []const u8 {
        return "animalia";
    }
};

/// `class Dog extends Animal`: the base is embedded, not inherited.
pub const Dog = struct {
    pub const napi_extends = Animal;

    tricks: u32 = 0,
    animal: Animal,

    pub fn init(name: []const u8) !Dog {
        return .{ .animal = try Animal.init(name, 4) };
    }

    pub fn learn(self: *Dog) u32 {
        self.tricks += 1;
        return self.tricks;
    }

    /// Overrides `Animal.describe`.
    pub fn describe(self: *const Dog, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s} the dog knows {d} tricks", .{ self.animal.name, self.tricks });
    }
};

/// Accepts an `Animal` or anything derived from it.
pub fn legCount(animal: *const Animal) u32 {
    return animal.legs;
}
```

```js
const dog = new addon.Dog('Rex')
dog instanceof addon.Animal  // true
dog.name                     // 'Rex' (an Animal field)
dog.describe()               // 'Rex the dog knows 0 tricks' (overridden)
addon.Dog.kingdom()          // 'animalia' (statics are inherited)
addon.legCount(dog)          // 4
class Puppy extends addon.Dog {} // JS subclasses work too
```

The `.d.ts` says `export declare class Dog extends Animal`. On Node.js a
base method cannot be borrowed for a derived instance through
`Base.prototype.method.call(derived)` (V8 ties each native method to its
class); calling it on the instance works everywhere.

## Holding other instances

`napi.Reference(T)` keeps another instance alive from Zig - as a field of a
class, for example. Release it in `deinit`:

```zig
/// Keeps another instance alive with a strong reference.
pub const Leash = struct {
    dog: napi.Reference(Dog),
    length: f64,

    pub fn init(dog: napi.Reference(Dog), length: f64) Leash {
        return .{ .dog = dog, .length = length };
    }

    pub fn deinit(self: *Leash, env: napi.Env) void {
        self.dog.deinit(env);
    }

    pub fn teach(self: *Leash) u32 {
        return self.dog.ptr.learn();
    }
};
```

To refer to an instance *without* keeping it alive, use
[`napi.WeakRef`](/guide/values#weakref).

## Generic classes

A type function is exported once per instantiation you name; each is a
separate class, and the `.d.ts` adds an `interface` they all implement:

```zig
fn Stack(comptime T: type) type {
    return struct {
        items: std.ArrayList(T) = .empty,

        const Self = @This();

        pub fn init() Self {
            return .{};
        }

        pub fn push(self: *Self, item: T) !void {
            // ...
        }

        /// The last item, removed; null when empty.
        pub fn pop(self: *Self, alloc: std.mem.Allocator) !?T {
            // ...
        }
    };
}

pub const NumberStack = Stack(f64);
pub const StringStack = Stack([]const u8);
```

```ts
export interface Stack<T> {
  push(item: T): void
  /** The last item, removed; null when empty. */
  pop(): T | null
}
export declare class NumberStack implements Stack<number> { /* ... */ }
export declare class StringStack implements Stack<string> { /* ... */ }
```

At run time `NumberStack` and `StringStack` are different constructors, each
checking its own element type (`new NumberStack().push('x')` is a
`TypeError`); the interface exists only in TypeScript.

## Factory-only classes

`pub const napi_constructor = false;` makes a class JS cannot `new`: its
instances come from Zig (factories, results). The `.d.ts` says
`private constructor()`.

```zig
pub const Voucher = struct {
    number: u32,

    pub const napi_constructor = false;

    var issued: u32 = 0;

    pub fn issue() Voucher {
        issued += 1;
        return .{ .number = issued };
    }
};
```

```js
addon.Voucher.issue().number // 1
new addon.Voucher()          // TypeError: Voucher cannot be constructed with 'new': its instances come from the addon
```

## Generator classes

`pub const napi_iterator = .sync;` (or `.async`) makes the instances
iterators themselves. The struct's `next`, `ret` and `throw` are *hooks*
behind the JS `next(value)`, `return(value)` and `throw(error)`; the class
gets `[Symbol.iterator]()` returning `this`, and its prototype inherits
`Iterator.prototype`, so `for...of`, spreading and the iterator helpers
work.

```zig
pub const Fib = struct {
    current: u64 = 0,
    following: u64 = 1,

    pub const napi_iterator = .sync;

    pub fn init() Fib {
        return .{};
    }

    /// The next number; `next(n)` first skips `n` numbers. null = done.
    pub fn next(self: *Fib, skip: ?u32) ?u64 {
        for (0..skip orelse 0) |_| _ = self.advance();
        return self.advance();
    }

    fn advance(self: *Fib) u64 {
        const value = self.following;
        self.following += self.current;
        self.current = value;
        return value;
    }

    /// Optional: `return(reason)`; the result is the final value.
    pub fn ret(self: *Fib, alloc: std.mem.Allocator, reason: ?[]const u8) !?[]const u8 {
        _ = self;
        const text = reason orelse return null;
        return try std.ascii.allocUpperString(alloc, text);
    }
};
```

```js
const fib = new addon.Fib()
fib.next()                    // { value: 1, done: false }
fib.next(2)                   // { value: 3, done: false } (skipped 1 and 2)
fib instanceof Iterator       // true
;[...new addon.Fib().take(5)] // [1, 1, 2, 3, 5] (iterator helpers, where the runtime has them)
fib.return('bye')             // { value: 'BYE', done: true }
fib.next()                    // { done: true }
```

- Hooks are called like methods (`napi.Env`, `Allocator`, `napi.This` are
  injected) with at most one JS argument, converted *before* the hook runs:
  a bad argument throws and changes nothing.
- `throw` may answer with an item (the generator goes on), `null` (done), an
  error, or `napi.Outcome(?Item)` with `.threw` to rethrow a value.
- Without `ret` / `throw` hooks, `return()` and `throw()` just close the
  generator. Once done, the hooks are not called again.
- `.async`: `next` / `return` / `throw` return promises, and the hooks run
  on the thread pool one step at a time, like an
  [`AsyncIterator`](/guide/streams#async-iterators) (`next` may take a
  `napi.Waker` and return `napi.Poll`). Other methods can run on the JS
  thread while a step runs, so share state through atomics or a lock (see
  `Inbox` in `examples/async`). From 1.13 the prototype inherits
  `%AsyncIteratorPrototype%`, found through a `ReadableStream`'s async
  iterator without running a script (where the runtime has none, it
  inherits nothing).
- The `.d.ts` declares `implements Iterator<Y, R, N>` /
  `AsyncIterator<Y, R, N>` and the protocol members.
- JS subclasses work (`class Child extends addon.Fib {}`), and so does
  `napi_extends`, below.

### Generator classes and `napi_extends` <Badge type="tip" text="1.15; stable from 1.18" />

A generator class can extend a class, be extended, or both, with
`napi_extends` as for any class. From `examples/class`, whose `Fib` is the
one above with an optional `limit` for `init`:

```zig
/// A plain class that extends a generator class: it inherits the protocol
/// (`Fib`'s hooks run on its embedded `Fib`) and adds a method.
pub const ScaledFib = struct {
    pub const napi_extends = Fib;

    fib: Fib,
    factor: u32,

    pub fn init(factor: u32, limit: ?u32) ScaledFib {
        return .{ .fib = Fib.init(limit), .factor = factor };
    }

    pub fn scaled(self: *const ScaledFib) u64 {
        return self.fib.current * self.factor;
    }
};

/// A generator class that extends a plain class (`Tape`, with a label
/// and a `reads` counter).
pub const Countdown = struct {
    pub const napi_extends = Tape;
    pub const napi_iterator = .sync;

    tape: Tape,
    left: u32,

    pub fn init(title: []const u8, from: u32) !Countdown {
        return .{ .tape = try Tape.init(title), .left = from };
    }

    pub fn deinit(self: *Countdown) void {
        self.tape.deinit();
    }

    pub fn next(self: *Countdown) ?u32 {
        if (self.left == 0) return null;
        self.tape.reads += 1;
        defer self.left -= 1;
        return self.left;
    }
};

/// A generator class that extends another: its hooks replace `Fib`'s.
pub const EvenFib = struct {
    pub const napi_extends = Fib;
    pub const napi_iterator = .sync;

    fib: Fib,
    skipped: u32 = 0,

    pub fn init(limit: ?u32) EvenFib {
        return .{ .fib = Fib.init(limit) };
    }

    pub fn next(self: *EvenFib) !?u64 {
        while (try self.fib.next(null)) |n| {
            if (n % 2 == 0) return n;
            self.skipped += 1;
        }
        return null;
    }
};
```

```js
const scaled = new addon.ScaledFib(3, 5)
scaled instanceof addon.Fib            // true
scaled.next(2)                         // { value: 2, done: false }
scaled.scaled()                        // 6
const countdown = new addon.Countdown('launch', 3)
countdown instanceof addon.Tape        // true
;[...countdown]                        // [3, 2, 1]
countdown.reads                        // 3
;[...new addon.EvenFib(10)]            // [2, 8, 34]
```

- **A plain class extending a generator class** inherits the protocol: the
  base's hooks run on the embedded base, and the prototype chain reaches
  `Iterator.prototype` through the base's, so the helpers work too. A
  `next` or `throw` method of its own would replace the inherited member,
  so it is a compile error: make the class a generator class instead.
- **A generator class extending a plain class** has `next`, `return`,
  `throw` and `[Symbol.iterator]()` on its own prototype, whose parent is
  the base's prototype: a prototype has one parent, and `instanceof Base`
  must hold. `for...of`, `for await` and spreading work; the iterator
  helpers do not (wrap it: `Iterator.from(countdown).map(...)`).
- **A generator class extending another** (directly or through plain
  classes) runs its own hooks. Both must be of the same flavour (`.sync`
  or `.async`), and the hooks keep the base's types - the same items, no
  final value or the same one, the same argument type where both take one
  - or the build fails: the `.d.ts` (`class EvenFib extends Fib implements
  Iterator<...>`) would not type-check otherwise.
- Each generator class in the chain keeps its own iteration state (and,
  `.async`, its own engine) in the instance. That shows only where a host
  lets a base's method run on a derived instance (Bun, Deno, WebAssembly -
  V8 under Node.js throws `Illegal invocation`): `Fib.prototype.next.call(even)`
  then steps the embedded `Fib` with `Fib`'s state, and an async base's
  steps may run alongside the derived class's.
- The most derived `deinit` runs once the instance is collected and no
  async step uses it (see `Ticker`, `NamedTicker` and `DoubleTicker` in
  `examples/class` for the async flavour).

## Classes defined at run time

When members are only known at run time, `napi.defineClass(env, name,
constructor, properties)` builds a class from a list of `napi.Property`, and
`napi.defineProperties(object, properties)` adds properties to an existing
object. Functions are converted like exports. Zig has no closures, so a
property can be *bound* to data: `napi.bind(env, value)` moves a value into
memory owned by the env, and each bound function receives it as its first
parameter. It is released (`D.deinit`) when the env shuts down, not on GC.

```zig
const Scale = struct { factor: f64 };

fn constructUnit(this: napi.This, symbol: []const u8, ratio: f64) !void {
    try this.value.set("symbol", symbol);
    try this.value.set("ratio", ratio);
}

fn ratioOf(this: napi.This) !f64 {
    return (try this.value.get("ratio")).as(f64, undefined);
}

fn toBase(this: napi.This, amount: f64) !f64 {
    return amount * try ratioOf(this);
}

fn scaledRatio(scale: *const Scale, this: napi.This) !f64 {
    return scale.factor * try ratioOf(this);
}

fn setFactor(scale: *Scale, factor: f64) !void {
    if (!(factor > 0)) return error.FactorMustBePositive;
    scale.factor = factor;
}

fn baseUnit(scale: *const Scale, alloc: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(alloc, "base x{d}", .{scale.factor});
}

pub fn defineUnitClass(env: napi.Env, name: []const u8, factor: f64) !napi.Typed(napi.Value, "UnitClass") {
    const scale = try napi.bind(env, Scale{ .factor = factor });
    return .{
        .value = try napi.defineClass(env, name, constructUnit, &[_]napi.Property{
            .method("toBase", toBase, null),
            .accessor("scaled", scaledRatio, setFactor, scale),
            // (A call on a decl literal needs the type spelled out.)
            napi.Property.method("base", baseUnit, scale).with(.{ .static = true }),
            .value("system", try env.createString("metric")),
        }),
    };
}

/// The constructor `defineUnitClass` returns.
pub const UnitClass = napi.Typed(napi.Value, "{ new (symbol: string, ratio: number): Unit; base(): string }");
pub const Unit = napi.Typed(napi.Value, "{ symbol: string; ratio: number; scaled: number; system: string; toBase(amount: number): number }");
```

```js
const Meter = addon.defineUnitClass('Meter', 2)
const km = new Meter('km', 1000)
km.toBase(2)   // 2000
km.scaled      // 2000
Meter.base()   // 'base x2'
km.system      // 'metric'
```

`.with(.{ .writable, .enumerable, .configurable, .static })` sets
attributes; keys may be strings or `napi.Symbol`s.

## Lifetimes

A class instance lives until its JS object is collected; `deinit` then
runs. Memory the instance owns must come from a long-lived allocator such as
`napi.allocator`, never from a call's arena. See
[Allocators & memory](/guide/memory).
