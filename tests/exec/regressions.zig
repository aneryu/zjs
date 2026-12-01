//! Exec integration tests: regressions.
const std = @import("std");
const zjs = @import("zjs");
const repeat = @import("../harness/repeat.zig").repeat;
const engine = zjs;
const core = zjs.core;
const helpers = @import("../harness.zig");
const op = zjs.bytecode.opcode.op;
const common = @import("common.zig");
const InterruptTestState = common.InterruptTestState;

test "descriptor contract rejects malformed input before proxy or conversion callbacks" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval(
        \\globalThis.reviewCalls = 0;
        \\globalThis.reviewProxy = new Proxy({}, {
        \\  get defineProperty() { reviewCalls++; return () => true; }
        \\});
        \\globalThis.reviewArray = [];
        \\globalThis.reviewTyped = new Uint8Array(1);
        \\globalThis.reviewValue = { valueOf() { reviewCalls++; return 1; } };
    );
    const rt = js.runtime;
    const global = try zjs.exec.zjs_vm.contextGlobal(js.context);
    const proxy = try core.Object.expect(try global.getProperty(try rt.internAtom("reviewProxy")));
    const array = try core.Object.expect(try global.getProperty(try rt.internAtom("reviewArray")));
    const typed = try core.Object.expect(try global.getProperty(try rt.internAtom("reviewTyped")));
    const value = try global.getProperty(try rt.internAtom("reviewValue"));
    const bad = core.Descriptor{ .value_present = true, .value = value };
    const ops = zjs.exec.object_ops;
    try std.testing.expectError(error.InvalidPropertyDescriptor, ops.proxyDefineOwnProperty(js.context, global, proxy, core.atom.ids.name, bad));
    try std.testing.expectError(error.InvalidPropertyDescriptor, ops.defineOwnPropertyVm(js.context, global, proxy, core.atom.ids.name, bad, .return_false));
    try std.testing.expectError(error.InvalidPropertyDescriptor, ops.defineOwnPropertyVm(js.context, global, array, core.atom.ids.length, bad, .return_false));
    try std.testing.expectError(error.InvalidPropertyDescriptor, zjs.exec.array_ops.typedArrayDefineOwnPropertyVm(js.context, global, typed, core.Atom.taggedInt(0), bad));
    _ = try js.eval("assert.sameValue(reviewCalls, 0); assert.sameValue(reviewArray.length, 0); assert.sameValue(reviewTyped[0], 0);");
}

test "object key merge preserves numeric string symbol and mapped argument order" {
    try helpers.expectPrints(
        \\const first = Symbol("first"), last = Symbol("last");
        \\const o = { b: 1, "4294967295": 1, "01": 1, "-0": 1 };
        \\o[last] = 1; o[4294967294] = 1; o[2147483648] = 1;
        \\o[10] = 1; o[2] = 1; o[0] = 1; o[first] = 1;
        \\delete o.b; o.b = 2;
        \\print(Reflect.ownKeys(o).map(String).join("|"));
        \\const a = [0, 1, 2]; a.label = 1; a[first] = 2;
        \\print(Reflect.ownKeys(a).map(String).join("|"));
        \\delete a[1]; a[9] = 9; a[4294967294] = 3;
        \\print(Reflect.ownKeys(a).map(String).join("|"));
        \\(function (a, b, c, d, e) {
        \\  const args = arguments;
        \\  delete args[1];
        \\  Object.defineProperty(args, "2", { enumerable: false });
        \\  Object.defineProperty(args, "3", { value: 30, writable: false });
        \\  args[8] = 8; args[6] = 6; args[2147483648] = 1;
        \\  print(Object.getOwnPropertyNames(args).join("|"));
        \\  print(Object.keys(args).join("|"));
        \\  c = 22; d = 33; print(args[2], args[3]);
        \\})(0, 1, 2, 3, 4);
    ,
        \\0|2|10|2147483648|4294967294|4294967295|01|-0|b|Symbol(last)|Symbol(first)
        \\0|1|2|length|label|Symbol(first)
        \\0|2|9|4294967294|length|label|Symbol(first)
        \\0|2|3|4|6|8|2147483648|length|callee
        \\0|3|4|6|8|2147483648
        \\22 30
        \\
    );
}

test "object key merge covers empty and entirely detached mapped runs" {
    try helpers.expectPrints(
        \\print(Reflect.ownKeys({}).length);
        \\(function (a, b) {
        \\  delete arguments[0]; delete arguments[1];
        \\  arguments[5] = 5; arguments[2] = 2;
        \\  print(Object.getOwnPropertyNames(arguments).join("|"));
        \\})(0, 1);
        \\(function (a, b) {
        \\  print(Object.keys(arguments).join("|"));
        \\})(0, 1, 2, 3);
    ,
        \\0
        \\2|5|length|callee
        \\0|1|2|3
        \\
    );
}

test "descriptor compatibility agrees for ordinary properties and proxy invariants" {
    try helpers.expectPrints(
        \\const getter = function () { return 1; };
        \\const cases = [
        \\  [{ value: NaN }, { value: NaN }],
        \\  [{ value: 0 }, { value: -0 }],
        \\  [{ value: 1 }, { writable: true }],
        \\  [{ value: 1 }, {}],
        \\  [{ value: 1 }, { get: getter }],
        \\  [{ get: getter }, { get: getter }],
        \\  [{ get: getter }, { get: function () {} }],
        \\  [{ get: getter }, { set: undefined }],
        \\  [{ value: 1 }, { enumerable: true }],
        \\  [{ value: 1, configurable: true }, { get: getter }]
        \\];
        \\for (const pair of cases) {
        \\  const ordinary = {}, target = {};
        \\  Object.defineProperty(ordinary, "x", pair[0]);
        \\  Object.defineProperty(target, "x", pair[0]);
        \\  const proxy = new Proxy(target, { defineProperty() { return true; } });
        \\  let accepted;
        \\  try { accepted = Reflect.defineProperty(proxy, "x", pair[1]); }
        \\  catch (e) { if (!(e instanceof TypeError)) throw e; accepted = false; }
        \\  print(Reflect.defineProperty(ordinary, "x", pair[1]), accepted);
        \\}
    ,
        \\true true
        \\false false
        \\false false
        \\true true
        \\false false
        \\true true
        \\false false
        \\true true
        \\false false
        \\true true
        \\
    );
}

test "an Atomics.waitAsync promise fulfills like any other promise" {
    // Every reaction runs, in order, and `await` on it resumes the module
    // body. The module graph's scheduler delivers the notify completion.
    try expectModuleGraphPrints(&.{},
        \\const ia = new Int32Array(new SharedArrayBuffer(16));
        \\const r = Atomics.waitAsync(ia, 0, 0);
        \\r.value.then(v => print("A", v));
        \\r.value.then(v => print("B", v));
        \\r.value.then(v => print("C", v)).then(() => print("C2"));
        \\Promise.all([r.value]).then(v => print("all", v[0]));
        \\Atomics.notify(ia, 0);
        \\print("await", await r.value);
    ,
        \\A ok
        \\B ok
        \\C ok
        \\await ok
        \\C2
        \\all ok
        \\
    );
}

test "engine-built rejected promises follow RejectPromise and Promise.any uses the intrinsic AggregateError" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    js.context.setTrackUnhandledRejections(true);
    // An async generator method called on a bad receiver returns a promise
    // the engine builds already rejected: it is tracked like any rejection,
    // and subscribing to it reports it handled.
    _ = try js.eval("globalThis.p = Object.getPrototypeOf(async function* () {}).prototype.next.call({});");
    try std.testing.expect(js.context.hasUnhandledRejection());
    _ = try js.eval("p.catch(() => {});");
    try std.testing.expect(!js.context.hasUnhandledRejection());

    _ = try js.eval(
        \\const Intrinsic = AggregateError;
        \\globalThis.AggregateError = function () {};
        \\Promise.any([]).catch(e => { globalThis.aggregate = e; });
    );
    try js.runJobs();
    _ = try js.eval(
        \\assert.sameValue(Object.getPrototypeOf(aggregate), Intrinsic.prototype);
        \\assert.sameValue(Array.isArray(aggregate.errors), true);
    );
}

test "Proxy ownKeys, for-in and with follow the spec lookup order" {
    try helpers.expectPrints(
        \\var log = [];
        \\// [[OwnPropertyKeys]] reads every target key before checking invariants.
        \\var t = {}; Object.defineProperty(t, "x", { value: 1 }); t.y = 2;
        \\var inner = new Proxy(t, { getOwnPropertyDescriptor(tt, k) {
        \\  log.push(k); if (k === "y") throw new RangeError("y"); return Reflect.getOwnPropertyDescriptor(tt, k); } });
        \\try { Reflect.ownKeys(new Proxy(inner, { ownKeys() { return []; } })); } catch (e) { log.push(e.name); }
        \\print(log.join());
        \\// A listed key with no property does not hide the prototype's.
        \\var keys = [];
        \\for (var k in new Proxy(Object.create({ x: 1 }), { ownKeys() { return ["x"]; } })) keys.push(k);
        \\print(keys.join());
        \\// `this` and `new.target` never consult a with object.
        \\var seen = [];
        \\var env = new Proxy({ this: 1 }, { has(target, key) { seen.push(String(key)); return false; } });
        \\var kind = (function () { with (env) { return typeof this; } }).call({});
        \\function F() { with (env) { this.hasTarget = new.target !== void 0; } }
        \\print(kind, new F().hasTarget, seen.join("|"));
    ,
        \\x,y,RangeError
        \\x
        \\object true 
        \\
    );
}

test "Proxy ownKeys completes array-like reads before duplicate rejection" {
    try helpers.expectPrints(
        \\function probe(keys, failLate) {
        \\  const log = [];
        \\  const target = new Proxy({}, {
        \\    isExtensible(t) { log.push("target"); return Reflect.isExtensible(t); }
        \\  });
        \\  const result = {
        \\    get length() { log.push("length"); return 3; },
        \\    get 0() { log.push("0"); return keys[0]; },
        \\    get 1() { log.push("1"); return keys[1]; },
        \\    get 2() { log.push("2"); if (failLate) throw new RangeError("late"); return "last"; }
        \\  };
        \\  try { Reflect.ownKeys(new Proxy(target, { ownKeys() { return result; } })); }
        \\  catch (e) { log.push(e.name); }
        \\  print(log.join("|"));
        \\}
        \\probe(["same", "same"], true);
        \\probe(["same", "same"], false);
        \\const s = Symbol("same"); probe([s, s], false);
        \\probe(["same", 1], true);
        \\probe([Symbol("same"), Symbol("same")], false);
    ,
        \\length|0|1|2|RangeError
        \\length|0|1|2|TypeError
        \\length|0|1|2|TypeError
        \\length|0|1|TypeError
        \\length|0|1|2|target
        \\
    );
}

test "Proxy ownKeys shared membership preserves required keys and trap order" {
    // Step 16 classifies a vanished descriptor as configurable. For a
    // non-extensible target, step 21 still requires that snapshot key. The
    // local QuickJS skips it; the spec and V8 both require the final TypeError.
    try helpers.expectPrints(
        \\const symbol = Symbol("required");
        \\const target = { optional: 1 };
        \\Object.defineProperty(target, "fixed", { value: 2 });
        \\Object.defineProperty(target, symbol, { value: 3 });
        \\function check(keys) {
        \\  try { print(Reflect.ownKeys(new Proxy(target, { ownKeys() { return keys; } })).map(String).join("|")); }
        \\  catch (e) { print(e.name); }
        \\}
        \\check([symbol, "fixed", "extra"]);
        \\check(["optional", "fixed"]);
        \\Object.preventExtensions(target);
        \\check([symbol, "fixed", "optional"]);
        \\check([symbol, "fixed"]);
        \\check([symbol, "fixed", "optional", "extra"]);
        \\const log = [];
        \\const t = { a: 1, b: 2 }; Object.preventExtensions(t);
        \\const inner = new Proxy(t, {
        \\  isExtensible(o) { log.push("extensible"); return Reflect.isExtensible(o); },
        \\  ownKeys(o) { log.push("keys"); return Reflect.ownKeys(o); },
        \\  getOwnPropertyDescriptor(o, k) {
        \\    log.push(k); if (k === "a") delete o.b;
        \\    return Reflect.getOwnPropertyDescriptor(o, k);
        \\  }
        \\});
        \\try { Reflect.ownKeys(new Proxy(inner, { ownKeys() { return ["a"]; } })); }
        \\catch (e) { log.push(e.name); }
        \\print(log.join("|"));
    ,
        \\Symbol(required)|fixed|extra
        \\TypeError
        \\Symbol(required)|fixed|optional
        \\TypeError
        \\TypeError
        \\extensible|keys|a|b|TypeError
        \\
    );
}

test "Proxy ownKeys retains generated keys across descriptor GC" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    js.runtime.forcePreciseRootScanForTest();
    _ = try js.eval(
        \\let checks = 0;
        \\const target = {}; Object.defineProperty(target, "fixed", { value: 1 });
        \\const inner = new Proxy(target, {
        \\  getOwnPropertyDescriptor(o, k) {
        \\    checks++; $262.gc();
        \\    return Reflect.getOwnPropertyDescriptor(o, k);
        \\  }
        \\});
        \\const outer = new Proxy(inner, {
        \\  ownKeys() {
        \\    return { length: 2, get 0() { return Symbol("temporary"); }, get 1() { return "fixed"; } };
        \\  }
        \\});
        \\const keys = Reflect.ownKeys(outer);
        \\assert.sameValue(checks, 1);
        \\assert.sameValue(keys.length, 2);
        \\assert.sameValue(keys[0].description, "temporary");
        \\assert.sameValue(keys[1], "fixed");
    );
    try std.testing.expectEqual(@as(usize, 0), js.runtime.atoms.atom_audit_stale_edge);
}

test "native constructors, toString names and construct errors" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();
    const result = try js.eval(
        \\// A constructor-only native called inside another native construct is
        \\// still a call, not a construct.
        \\var inner;
        \\var holder = { D: DOMException };
        \\new DOMException({ toString() { try { holder.D("x"); inner = "no throw"; } catch (e) { inner = e.name; } return "m"; } });
        \\assert.sameValue(inner, "TypeError");
        \\// toString names a built-in by [[InitialName]], not its current name.
        \\Object.defineProperty(Math.max, "name", { value: "renamed" });
        \\assert(String(Math.max).startsWith("function max("));
        \\assert(String(Object.getOwnPropertyDescriptor(Map.prototype, "size").get).startsWith("function get size("));
        \\assert.throws(TypeError, () => new Number(Symbol()));
        \\try { new Number(Symbol()); } catch (e) { assert.sameValue(e.message, "cannot convert symbol to number"); }
        \\try { new DataView(); } catch (e) { assert.sameValue(e.message.length > 0, true); }
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "parameter initializers see the parameter-scope arguments through classes and eval" {
    try helpers.expectPrints(
        \\function withEval(a = class {}) { return eval("1"); }
        \\function withArrow(a = class {}, b = () => arguments) { return b().length; }
        \\function evalInArrow(p = 1, q = () => eval("arguments.length")) { return q(); }
        \\function same(a, q = () => eval("arguments")) { return q() === arguments; }
        \\print(withEval(), withArrow(undefined, undefined), evalInArrow(7, undefined, 9), same(1));
    ,
        \\1 2 3 true
        \\
    );
}

test "RegExp string protocol keeps unclamped positions and ToStrings fallback patterns" {
    try helpers.expectPrints(
        \\var r = /./g, n = 0;
        \\var results = [Object.assign(["XYZ"], { index: 2 }), Object.assign([""], { index: 3 })];
        \\r.exec = () => n < 2 ? results[n++] : null;
        \\print(RegExp.prototype[Symbol.replace].call(r, "abc", "[$&]"));
        \\var m = /a/g; Object.defineProperty(m, Symbol.match, { value: undefined });
        \\print(JSON.stringify("x/a/gxa".match(m)));
        \\var s = /a/g; Object.defineProperty(s, Symbol.search, { value: undefined });
        \\print("xa/a/g".search(s));
        \\try { Array.prototype.toString.call(null); } catch (e) { print(e.message); }
    ,
        \\ab[XYZ]
        \\["/a/g"]
        \\2
        \\cannot convert undefined or null to object
        \\
    );
}

test "function expression names, Annex B block functions and var arguments resolve per spec" {
    try helpers.expectPrints(
        \\// The name's environment is outside the parameters and vars.
        \\print((function x(x) { eval(""); return x; })(5), (function x() { var x = 6; eval(""); return x; })());
        \\// Only the function's own eval var object may shadow its name.
        \\with ({ a: 3 }) print((function a() { return eval("typeof a"); })());
        \\print((function b() { eval("var b = 1"); return typeof b; })());
        \\// A same-scope redefinition does not bypass an enclosing let.
        \\{ let c = 5; { function c() {} function c() {} } }
        \\print(typeof c);
        \\(function (x = 1) { var arguments = 2; var arguments; print(arguments); })();
        \\try { eval("if (1) function q() { try {} catch ([e]) { function e() {} } }"); print("accepted"); } catch (e) { print(e.name); }
        \\// Eval inside a catch block sees a `with` in that block first.
        \\try { throw 7; } catch (b) { with ({ b: 3 }) { print(eval("b")); } }
        \\// Strict parameter initializers share the arguments object.
        \\print((function () { "use strict"; return (function (x = eval("arguments")) { return x.length; })(undefined, 2, 3); })());
        \\// A closure made by eval finds the nearer let before the with object,
        \\// and a catch parameter before the eval's own var.
        \\with ({ f: 1 }) { let f = 5; print(eval("(function () { print; return f; })()")); }
        \\(function () { try { throw 7; } catch (b) { eval("var b = 2; (function () { print(b); })();"); } })();
    ,
        \\5 6
        \\function
        \\number
        \\undefined
        \\2
        \\SyntaxError
        \\3
        \\3
        \\5
        \\2
        \\
    );

    // Script code copies a block `function arguments` to a var (B.3.2.2).
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval("{ function arguments() {} } assert.sameValue(typeof arguments, 'function');");
}

test "String.prototype.repeat follows the spec count checks and names its RangeErrors" {
    try helpers.expectPrints(
        \\print(JSON.stringify("".repeat(2 ** 31)), JSON.stringify("ab".repeat(2.9)), JSON.stringify("ab".repeat(NaN)));
        \\for (const [s, n] of [["a", -1], ["", Infinity], ["ab", 1e300]]) {
        \\  try { s.repeat(n); } catch (e) { print(e.name, e.message); }
        \\}
    ,
        \\"" "abab" ""
        \\RangeError invalid repeat count
        \\RangeError invalid repeat count
        \\RangeError invalid string length
        \\
    );
}

test "Array and String index arguments of any magnitude do not overflow" {
    try helpers.expectPrints(
        \\print([1].at(1e300), [1].at(-1e300), new Uint8Array(3).at(2 ** 63), JSON.stringify([[1]].flat(1e300)));
        \\print(JSON.stringify(["a".charAt(1e300), "abc".slice(-1e300), "abc".substring(0, 1e300), "abc".substr(1e300), "abc".substr(0, 1e300), "abc".substr(-1e300, 2)]));
    ,
        \\undefined undefined undefined [1]
        \\["","abc","abc","","abc","ab"]
        \\
    );
}

test "Proxy invariants call IsExtensible on a proxy target and order getOwnPropertyDescriptor steps" {
    try helpers.expectPrints(
        \\const inner = new Proxy(Object.preventExtensions({ a: 1 }), {});
        \\try { Reflect.defineProperty(new Proxy(inner, { defineProperty() { return true; } }), "b", { value: 1 }); } catch (e) { print(e.name); }
        \\try { Reflect.has(new Proxy(inner, { has() { return false; } }), "a"); } catch (e) { print(e.name); }
        \\function run(result) {
        \\  const log = [];
        \\  const target = new Proxy({}, {
        \\    getOwnPropertyDescriptor(t, k) { log.push("gopd"); return Reflect.getOwnPropertyDescriptor(t, k); },
        \\    isExtensible(t) { log.push("isExtensible"); return Reflect.isExtensible(t); },
        \\  });
        \\  try { Object.getOwnPropertyDescriptor(new Proxy(target, { getOwnPropertyDescriptor() { return result; } }), "x"); } catch (e) { log.push(e.name); }
        \\  print(log.join());
        \\}
        \\run(undefined); run(1); run({ value: 1, configurable: true });
    ,
        \\TypeError
        \\TypeError
        \\gopd
        \\TypeError
        \\gopd,isExtensible
        \\
    );
}

test "Iterator.prototype constructor setter ignores prototype properties" {
    try helpers.expectPrints(
        \\const IP = Iterator.prototype, set = Object.getOwnPropertyDescriptor(IP, "constructor").set;
        \\const o = Object.create(IP); o.constructor = 5;
        \\const d = Object.getOwnPropertyDescriptor(o, "constructor"); print(d.value, d.enumerable);
        \\try { IP.constructor = {}; } catch (e) { print(e.name); }
        \\const n = Object.create(IP); Object.defineProperty(n, "constructor", { value: 1, writable: false, configurable: true });
        \\try { set.call(n, 2); } catch (e) { print(e.name, n.constructor); }
        \\const t = {}; set.call(t); print("constructor" in t, IP.constructor === Iterator);
    ,
        \\5 true
        \\TypeError
        \\TypeError 1
        \\true true
        \\
    );
}

test "Reflect.set on a typed array index honors a proxy receiver's own descriptor" {
    try helpers.expectPrints(
        \\function run(gopd, defineResult) {
        \\  const log = [];
        \\  const r = new Proxy({}, {
        \\    getOwnPropertyDescriptor() { log.push("gopd"); return gopd; },
        \\    defineProperty(t, k, d) { log.push("define " + Object.keys(d).join("+")); if (defineResult) Reflect.defineProperty(t, k, d); return defineResult; },
        \\  });
        \\  print(Reflect.set(new Uint8Array(1), "0", 1, r), log.join(" | "));
        \\}
        \\run({ get() {}, configurable: true }, true);
        \\run(undefined, false);
        \\run({ value: 5, writable: true, configurable: true }, true);
        \\run({ value: 5, writable: false, configurable: true }, true);
    ,
        \\false gopd
        \\false gopd | define value+writable+enumerable+configurable
        \\true gopd | define value
        \\false gopd
        \\
    );
}

test "Uint8Array base64 and hex methods reject a view its resizable buffer no longer covers" {
    try helpers.expectPrints(
        \\const ab = new ArrayBuffer(8, { maxByteLength: 16 }), ta = new Uint8Array(ab, 4);
        \\ab.resize(2);
        \\for (const f of [() => ta.toHex(), () => ta.toBase64(), () => ta.setFromHex("00"), () => ta.setFromBase64("AA==")]) {
        \\  try { f(); } catch (e) { print(e.name, e.message); }
        \\}
    ,
        \\TypeError ArrayBuffer is detached or resized
        \\TypeError ArrayBuffer is detached or resized
        \\TypeError ArrayBuffer is detached or resized
        \\TypeError ArrayBuffer is detached or resized
        \\
    );
}

test "CreateDataProperty on typed arrays converts values through valueOf" {
    try helpers.expectPrints(
        \\print(new Uint8Array(1).map(() => ({ valueOf() { return 5; } }))[0]);
        \\print(new BigInt64Array(1).map(() => ({ valueOf() { return 3n; } }))[0]);
        \\const a = [1, 2, 3]; a.constructor = { [Symbol.species]: function () { return new Uint8Array(1); } };
        \\try { a.map(x => x); } catch (e) { print(e.name, e.message); }
        \\const d = new Uint8Array(1); Object.defineProperties(d, { 0: { value: { valueOf() { return 9; } } } }); print(d[0]);
        \\const ta = new Uint8Array(1);
        \\JSON.parse('{"a":1,"b":[5]}', function (k, v) { if (k === "a") this.b = ta; if (k === "0" && this === ta) return { valueOf() { return 7; } }; return v; });
        \\print(ta[0]);
    ,
        \\5
        \\3n
        \\TypeError cannot define typed array element
        \\9
        \\7
        \\
    );
}

test "ArrayBuffer, DataView, and typed array views follow the spec check order" {
    try helpers.expectPrints(
        \\const ab = new ArrayBuffer(8, { maxByteLength: 16 });
        \\const tracking = new DataView(ab, 4), fixed = new DataView(ab, 0, 8);
        \\ab.resize(2);
        \\for (const f of [() => tracking.getInt8(0), () => fixed.getInt8(10)]) { try { f(); } catch (e) { print(e.name); } }
        \\let calls = 0; const count = { valueOf() { calls++; return 1; } };
        \\try { new ArrayBuffer(8).resize(count); } catch (e) { print(e.name, calls); }
        \\const detached = new ArrayBuffer(1, { maxByteLength: 8 }); detached.transfer();
        \\try { detached.resize(-1); } catch (e) { print(e.name); }
        \\try { new Uint16Array(new ArrayBuffer(8), 1, count); } catch (e) { print(e.name, e.message, calls); }
        \\const gone = new ArrayBuffer(8); gone.transfer();
        \\try { new DataView(gone, 0, { valueOf() { throw new SyntaxError(); } }); } catch (e) { print(e.name); }
        \\const src = new ArrayBuffer(8, { maxByteLength: 16 }); new Uint8Array(src).set([1, 2, 3, 4, 5, 6, 7, 8]);
        \\src.constructor = { [Symbol.species]: function (n) { src.resize(3); return new ArrayBuffer(n); } };
        \\print([...new Uint8Array(src.slice(1, 7))].join());
        \\const view = new Uint8Array(new ArrayBuffer(8, { maxByteLength: 16 }), 6, 2); view.buffer.resize(4);
        \\let species; view.constructor = { [Symbol.species]: function (...a) { species = a.slice(1); return new Uint8Array(1); } };
        \\print(view.subarray().length, species.join());
        \\const a = [1, 2]; a.constructor = { [Symbol.species]: () => Object.defineProperty({}, "length", { value: 0, writable: false }) };
        \\a.constructor[Symbol.species] = function () { return Object.defineProperty({}, "length", { value: 0, writable: false }); };
        \\try { a.slice(0, 1); } catch (e) { print(e.name); }
    ,
        \\TypeError
        \\TypeError
        \\TypeError 0
        \\RangeError
        \\RangeError invalid offset 0
        \\TypeError
        \\2,3,0,0,0,0
        \\1 6,0
        \\TypeError
        \\
    );
}

test "RegExp rejects oversized classes and applies the Annex B decimal escape fallback" {
    try helpers.expectPrints(
        \\const half = (k) => String.fromCodePoint(...Array.from({ length: 35000 }, (_, i) => 0x10000 + 2 * (i + k)));
        \\try { new RegExp("[" + half(0) + half(35000) + "]", "u"); } catch (e) { print(e.name); }
        \\print(new RegExp("\\4294967296").test('"94967296'), /(a)\9999999999/.test("a9999999999"));
        \\try { new RegExp("\\4294967296", "u"); } catch (e) { print(e.name); }
    ,
        \\SyntaxError
        \\true true
        \\SyntaxError
        \\
    );
}

test "BigInt toString emits chunked digits correctly in every radix" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (const v of [2n ** 64n, -(2n ** 70n), 10n ** 40n + 7n, 3n ** 100n]) for (const r of [2, 3, 7, 16, 36]) out.push(v.toString(r));
        \\print(out.join("|"));
    ,
        \\10000000000000000000000000000000000000000000000000000000000000000|11112220022122120101211020120210210211221|45012021522523134134602|10000000000000000|3w5e11264sgsg|-10000000000000000000000000000000000000000000000000000000000000000000000|-101210022122111122111122201121110200210100021|-6106454640561632563653142|-400000000000000000|-6x5kxtvuwilukg|1110101100011001010011111000111000011010111001010010010111111101010111011100111110101011000010000000000000000000000000000000000000111|211112220011011200002021020221120011011121010121200011122112122221112100221111011122|162311002124535240363254156332200436351052226344|1d6329f1c35ca4bfabb9f5610000000007|cde0suu7bcgsn5rimwenzyeepz|101101001000110010100111100101001100111001101110110100001010110010110110100000111110111011101011101011010010100011111010101010111001111001110000001001111010001|10000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000|230231613340145623403214021055230445262243332056242021334|5a4653ca673768565b41f775d6947d55cf3813d1|ajmfwc7pep3zss2fwkm9zm45pd86w29
        \\
    );
}

test "JSON.parse reports nesting past the native stack as a stack overflow, not a syntax error" {
    try helpers.expectPrints(
        \\for (const reviver of [undefined, (k, v) => v]) {
        \\  try { JSON.parse("[".repeat(100000) + "]".repeat(100000), reviver); } catch (e) { print(e.name, e.message); }
        \\}
    ,
        \\InternalError stack overflow
        \\InternalError stack overflow
        \\
    );
}

test "arrow bodies and class field initializers do not inherit yield or await" {
    try helpers.expectPrints(
        \\for (const src of [
        \\  "function* g() { var f = () => { yield 1; }; }",
        \\  "function* g() { class C { x = yield 1; } }",
        \\  "async function f() { class C { x = await 1; } }",
        \\]) {
        \\  try { new Function(src); print("accepted"); } catch (e) { print(e.name); }
        \\}
        \\function* ok() { class C { w = function* () { yield 7; }; } yield* new C().w(); }
        \\print([...ok()].join());
    ,
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\7
        \\
    );
}

test "TDZ ReferenceErrors name the uninitialized binding" {
    try helpers.expectPrints(
        \\for (const src of ["foo; let foo;", "{ bar = 1; let bar; }", "class K extends K {}", "{ (() => zed)(); let zed; }"]) {
        \\  try { eval(src); } catch (e) { print(e.message); }
        \\}
    ,
        \\Cannot access 'foo' before initialization
        \\Cannot access 'bar' before initialization
        \\Cannot access 'K' before initialization
        \\Cannot access 'zed' before initialization
        \\
    );
}

test "Function constructor parses parameters and body separately" {
    try helpers.expectPrints(
        \\globalThis.injected = false;
        \\for (const args of [["}); injected = true; (function(){"], ["}), (function(){ return 42"], ["a /*", "*/){ return 9"]]) {
        \\  try { Function(...args); print("accepted"); } catch (e) { print(e.name); }
        \\}
        \\print(injected, Function("a = function(){ return 7 }", "return a()")(), Function("a", "b", "return a + b")(2, 3));
    ,
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\false 7 5
        \\
    );
}

test "Function.prototype.bind reads the prototype first and defines length before name" {
    try helpers.expectPrints(
        \\const log = [], proto = function () {};
        \\const p = new Proxy(function () {}, {
        \\  getPrototypeOf() { log.push("getPrototypeOf"); return proto; },
        \\  get(t, k) { log.push("get " + String(k)); return Reflect.get(t, k); },
        \\});
        \\const b = Function.prototype.bind.call(p);
        \\print(log.join(), Object.getPrototypeOf(b) === proto, Reflect.ownKeys(b).join());
    ,
        \\getPrototypeOf,get length,get name true length,name
        \\
    );
}

test "TypeScript as-expressions keep tighter operators and namespaces export destructured names" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try helpers.evalTypeScriptChecked(js,
        \\var y = 3;
        \\assert.sameValue(y as number + 1 * 2, 5);
        \\assert.sameValue(y as number - 1 as number + 10, 12);
        \\assert.sameValue(y satisfies number << 1, 6);
        \\namespace N { export const [a, b] = [1, 2]; export const { c } = { c: 3 }; const [hidden] = [0]; }
        \\assert.sameValue(N.a + N.b + N.c, 6);
        \\assert.sameValue("hidden" in N, false);
    , .{ .filename = "ts-review.ts" });
    try std.testing.expect(result.is(.undefined_value));
}

test "delete of an optional-chain private member is an early SyntaxError" {
    try helpers.expectPrints(
        \\const early = (src) => { try { new Function(src); return "ok"; } catch (e) { return e.name; } };
        \\print(early("class C { #x; m() { delete this?.#x; } }"),
        \\  early("class C { #x; m() { delete (this?.a.#x); } }"),
        \\  early("class C { #x; m() { delete this.#x; } }"));
        \\const o = { a: { b: 1 } };
        \\print(delete o?.a.b, delete o?.["a"], delete undefined?.a, JSON.stringify(o));
    ,
        \\SyntaxError SyntaxError SyntaxError
        \\true true true {}
        \\
    );
}

test "large functions compile past 65535 if statements and switch cases" {
    try helpers.expectPrints(
        \\const ifs = "let y = 0;" + "if (x) y++;".repeat(70000) + "return y;";
        \\const cases = "switch (x) {" + Array.from({ length: 20000 }, (_, i) => `case ${i}: x = -${i};`).join("") + "} return x;";
        \\print(new Function("x", ifs)(1), new Function("x", cases)(19999));
        \\if (true) function f() { return 1; } else function f() { return 2; }
        \\if (false) function g() { return 1; } else function g() { return 2; }
        \\print(f(), g());
    ,
        \\70000 -19999
        \\1 2
        \\
    );
}

test "common runtime TypeErrors and RangeErrors carry messages" {
    try helpers.expectPrints(
        \\const cases = [
        \\  "var u; u.x = 1", "var u; u['y'] = 1", "Symbol() + ''", "Symbol() * 1", "1n + 1", "+1n", "1n >>> 1n",
        \\  "[].length = -1", "Reflect.ownKeys(1)", "Reflect.construct(1)", "Object.setPrototypeOf({}, 1)",
        \\  "BigInt(1.5)", "BigInt(NaN)", "new ArrayBuffer(-1)", "new Set().union(1)", "Promise.resolve.call(1)",
        \\  "Promise.prototype.then.call(1)", "'use strict'; delete Object.prototype", "new (() => 1)", "new Math.max",
        \\  "new (class extends null {})", "class A extends 1 {}", "{ using x = 1; }", "DisposableStack.prototype.use.call({})",
        \\  "var s = new DisposableStack(); s.dispose(); s.use({})", "new DisposableStack().defer(1)",
        \\  "Date.prototype.getTime.call({})", "new Date(NaN).toISOString()",
        \\];
        \\const empty = [];
        \\for (const c of cases) {
        \\  try { (0, eval)(c); empty.push("no error: " + c); }
        \\  catch (e) { if (!e.message) empty.push(c); }
        \\}
        \\print(empty.length ? empty.join(" | ") : "ok");
    ,
        \\ok
        \\
    );
}

test "async generator drains every queued request after completion" {
    try helpers.expectPrints(
        \\var log = [];
        \\async function* g() { await null; }
        \\var it = g();
        \\it.next().then(v => log.push('1' + v.done));
        \\it.next().then(v => log.push('2' + v.done));
        \\it.return(7).then(v => log.push('3' + v.value));
        \\it.next().then(v => log.push('4' + v.done));
        \\it.throw('t').then(null, e => log.push('5' + e));
        \\async function* h() { try { yield 1; } finally { log.push('fin'); } }
        \\var j = h();
        \\j.next().then(() => log.push('a'));
        \\j.return(9).then(v => log.push('b' + v.value));
        \\j.next().then(v => log.push('c' + v.done));
        \\var p = Promise.resolve();
        \\for (var i = 0; i < 8; i++) p = p.then(() => 0);
        \\p.then(() => print(log.join()));
    ,
        \\1true,2true,a,fin,37,4true,5t,b9,ctrue
        \\
    );
}

test "builtins consume iterables through one Iterator Record" {
    try helpers.expectPrints(
        \\function mk(log, opts) {
        \\  let i = 0;
        \\  const it = {
        \\    get next() { log.push("N"); return function () {
        \\      log.push("n");
        \\      if (opts.throwNext) throw "t";
        \\      if (i++ >= 2) return { done: true };
        \\      return opts.badValue ? { done: false, get value() { throw "v"; } } : { done: false, value: [String(i), i] };
        \\    }; },
        \\    return() { log.push("r"); return {}; },
        \\  };
        \\  return { [Symbol.iterator]() { return it; } };
        \\}
        \\const users = { Map: x => new Map(x), Set: x => new Set(x), fromEntries: x => Object.fromEntries(x),
        \\  groupBy: x => Object.groupBy(x, v => v[0]), mapGroupBy: x => Map.groupBy(x, v => v), from: x => Array.from(x),
        \\  mapThrows: x => Array.from(x, () => { throw 0; }) };
        \\for (const [name, f] of Object.entries(users)) {
        \\  const out = [];
        \\  for (const opts of [{}, { throwNext: true }, { badValue: true }]) {
        \\    const log = [];
        \\    try { f(mk(log, opts)); } catch (e) {}
        \\    out.push(log.join(""));
        \\  }
        \\  print(name, out.join(" "));
        \\}
        \\function* g() { yield ["a", 1]; }
        \\const own = g(); own[Symbol.iterator] = () => [["b", 2]][Symbol.iterator]();
        \\print(JSON.stringify(Object.fromEntries(own)));
        \\const order = [];
        \\Array.from.call(function () { order.push("C"); }, { [Symbol.iterator]() { order.push("I"); return [][Symbol.iterator](); } });
        \\let reads = 0; const inst = Object.create(Iterator.prototype, { next: { get() { reads++; return () => ({ done: true }); } } });
        \\print(order.join(""), Iterator.from(inst) === inst, reads);
    ,
        \\Map Nnnn Nn Nn
        \\Set Nnnn Nn Nn
        \\fromEntries Nnnn Nn Nn
        \\groupBy Nnnn Nn Nn
        \\mapGroupBy Nnnn Nn Nn
        \\from Nnnn Nn Nn
        \\mapThrows Nnr Nn Nn
        \\{"b":2}
        \\CI true 1
        \\
    );
}

test "Date.parse applies the UTC offset before TimeClip and rejects trailing garbage" {
    try helpers.expectPrints(
        \\print(Date.parse('-271821-04-20T00:30:00.000+01:00'), Date.parse('+275760-09-12T23:30:00.000-01:00'));
        \\print(Date.parse('-271821-04-19T23:00:00.000-01:00'), Date.parse('+275760-09-13T01:00:00.000+01:00'));
        \\print(Date.parse('Jan 1 2000 UTC' + ' '.repeat(200)), Date.parse('Jan 1 2000 UTC' + ' '.repeat(120) + 'junk'));
        \\const msg = (f) => { try { f(); } catch (e) { return e.message; } };
        \\print(msg(() => Date.prototype.getTime.call({})), msg(() => new Date(NaN).toISOString()));
    ,
        \\NaN NaN
        \\-8640000000000000 8640000000000000
        \\946684800000 NaN
        \\not a Date object Date value is NaN
        \\
    );
}

test "AsyncDisposableStack awaits null resources once and before sync disposal" {
    try helpers.expectPrints(
        \\var n = 0, log = [];
        \\function tick() { if (n < 8) { n++; Promise.resolve().then(tick); } }
        \\Promise.resolve().then(tick);
        \\var s = new AsyncDisposableStack(); s.use(null); s.use(null); s.use(null);
        \\s.disposeAsync().then(() => log.push('nulls:' + n));
        \\var t = new AsyncDisposableStack();
        \\t.use({ [Symbol.dispose]() { log.push('sync:' + n); } });
        \\t.use(null);
        \\t.disposeAsync().then(() => log.push('mixed:' + n));
        \\AsyncDisposableStack.prototype.disposeAsync.call({}).catch(e => log.push(e.message));
        \\var p = Promise.resolve();
        \\for (var i = 0; i < 6; i++) p = p.then(() => 0);
        \\p.then(() => print(log.join()));
    ,
        \\sync:0,not an AsyncDisposableStack,nulls:2,mixed:2
        \\
    );
}

test "deep bound and proxy chains throw instead of exhausting the native stack" {
    // A native-stack depth test: 120k live chain objects make every stress
    // collection O(heap), which turned test-gc-stress from ~1 min into ~28.
    if (core.gc.forensics.stressing()) return error.SkipZigTest;
    try helpers.expectPrints(
        \\const safe = (f) => { try { f(); return "ok"; } catch (e) { return e instanceof InternalError ? "ok" : e.name; } };
        \\var b = function () {}; for (var i = 0; i < 20000; i++) b = b.bind();
        \\var p = function () {}; for (var i = 0; i < 100000; i++) p = new Proxy(p, {});
        \\print([() => b(), () => new b(), () => ({}) instanceof b, () => Reflect.construct(Object, [], b),
        \\  () => p(), () => new p(), () => p.x, () => Object.getPrototypeOf(p), () => Array.isArray(p)].map(safe).join());
        \\print(b.name.length);
        \\function T() {} Object.defineProperty(T, Symbol.hasInstance, { value: () => true });
        \\function B() {} const BB = B.bind(); Object.setPrototypeOf(BB, null);
        \\print(({}) instanceof T.bind(), new B() instanceof BB);
    ,
        \\ok,ok,ok,ok,ok,ok,ok,ok,ok
        \\120001
        \\true true
        \\
    );
}

test "500-deep parenthesized, array and object nesting parses within the default native stack" {
    // Each nesting level costs one pass through the expression grammar;
    // binary precedence levels used to take a native frame each, which
    // capped parenthesization near 330 levels.
    const depth = 500;
    try helpers.expectPrints(
        "print(" ++ &@as([depth]u8, @splat('(')) ++ "1" ++ &@as([depth]u8, @splat(')')) ++ ", " ++
            &@as([depth]u8, @splat('[')) ++ &@as([depth]u8, @splat(']')) ++ ".length, " ++
            "typeof " ++ repeat("{a:", depth) ++ "1" ++ &@as([depth]u8, @splat('}')) ++ ");",
        "1 1 object\n",
    );
}

test "Array methods are generic over String receivers and RegExp fast paths keep legacy statics" {
    try helpers.expectPrints(
        \\const A = Array.prototype;
        \\print(JSON.stringify([A.slice.call("abc", 1), A.toReversed.call("abc"), A.with.call("abc", 0, "w"), A.slice.call(function (a, b) {})]));
        \\const msg = (f) => { try { f(); return "ok"; } catch (e) { return e.message; } };
        \\print(msg(() => A.push.call("abc", 1)), "|", msg(() => A.pop.call("abc")), "|", msg(() => Uint8Array.prototype.at.call(1)));
        \\/(a)(b)/.test("xaby"); print(RegExp.$1, RegExp.$2, RegExp.leftContext);
        \\"xabyAB".replace(/(a)(b)/gi, "q"); print(RegExp.$1, RegExp.leftContext);
        \\print(JSON.stringify([new RegExp("a\u2028b").source, new RegExp("\\\n").source]));
    ,
        \\[["b","c"],["c","b","a"],["w","b","c"],[null,null]]
        \\'length' is read-only | could not delete property | not a TypedArray
        \\a b x
        \\A xaby
        \\["a\\u2028b","\\n"]
        \\
    );
}

test "class and Object edge semantics from the class/Object review" {
    try helpers.expectPrints(
        \\const name = (f) => { try { return f(); } catch (e) { return e.name + ":" + e.message; } };
        \\class A { constructor() { Object.defineProperty(this, "x", { value: 0 }); } }
        \\class B extends A { x = 1; }
        \\print(name(() => new B()));
        \\let setterHit = false;
        \\const recv = { set x(v) { setterHit = true; } };
        \\class S { m() { super.x = 1; } }
        \\print(name(() => S.prototype.m.call(recv)), setterHit);
        \\class P { #x; static f(o) { return #x in o in { true: 1 }; } static g(o) { return #x in o < 2; } }
        \\print(P.f(new P()), P.g(new P()));
        \\const E = eval("(class { async\nm() {} })"); print(Object.keys(new E()).join(), typeof E.prototype.m);
        \\print(name(() => eval("class eval {}")).split(":")[0]);
        \\const a = []; a[4294967294] = 1; a[100] = 1; Object.defineProperty(a, 1000, { value: 1, configurable: false });
        \\a.length = 5; print(a.length, Object.getOwnPropertyNames(a).join());
        \\let conversions = 0; const ro = [1]; Object.defineProperty(ro, "length", { writable: false });
        \\ro.length = { valueOf() { conversions++; return 1; } }; print(conversions);
        \\const rab = new ArrayBuffer(4, { maxByteLength: 8 });
        \\print(Reflect.preventExtensions(new Uint8Array(rab)), Reflect.preventExtensions(new Uint8Array(new ArrayBuffer(4))));
        \\print(name(() => Object.keys()), "|", name(() => Object.defineProperty({}, "a", 1)));
    ,
        \\TypeError:cannot redefine property
        \\TypeError:cannot set property 'x' false
        \\true true
        \\async function
        \\SyntaxError
        \\1001 100,1000,length
        \\0
        \\false true
        \\TypeError:cannot convert undefined or null to object | TypeError:property descriptor must be an object
        \\
    );
}

test "Set.prototype.symmetricDifference sees receiver mutations from set-like keys" {
    try helpers.expectPrints(
        \\const base = new Set(["a", "b", "c"]);
        \\const setLike = { size: 3, has() { return false; }, keys() {
        \\  base.delete("b"); base.add("q");
        \\  const it = ["c", "d", "e", "x"][Symbol.iterator](); return { next: () => it.next() };
        \\} };
        \\print([...base.symmetricDifference(setLike)].join(), [...base].join());
    ,
        \\a,q,d,e,x a,c,q
        \\
    );
}

test "parser reserved-word and optional-chain early errors plus collection constructor iteration" {
    try helpers.expectPrintsFresh(
        \\const parses = (src) => { try { (0, eval)(src); return "ok"; } catch (e) { return e.name; } };
        \\print(["new a?.b()", "new a?.b", "new a()?.b"].map((s) => parses("var a = function () { return {}; }; " + s)).join());
        \\print(["function let(){}", "(function static(){})", "var static = 1; ({static})", "var {package} = {package:1}",
        \\  "async function f(){ (function await(){}); }", "(async function await(){})", "function f(package){ 'use strict'; }",
        \\  "function yield(){ 'use strict'; }"].map(parses).join());
        \\const message = (src) => { try { (0, eval)(src); return "ok"; } catch (e) { return e.message; } };
        \\print(message("break;"), "|", message("({__proto__:1, __proto__:2})"));
        \\let seen;
        \\const proto = Object.getPrototypeOf([][Symbol.iterator]());
        \\proto.return = function () { seen = this.next(); return {}; };
        \\try { new WeakSet([{ a: 1 }, 1, { c: 3 }]); } catch (e) { print(e.message); }
        \\delete proto.return;
        \\print(JSON.stringify(seen.value));
    ,
        \\SyntaxError,SyntaxError,ok
        \\ok,ok,ok,ok,ok,SyntaxError,SyntaxError,SyntaxError
        \\'break' outside of a loop or switch | duplicate __proto__ property in object literal
        \\invalid value used in weak set
        \\{"c":3}
        \\
    );
}

test "scope and BigInt review regressions" {
    try helpers.expectPrints(
        \\const fs = [];
        \\for (let i = 0; i < 3; i++) { fs.push(() => i); continue; }
        \\outer: for (let j = 0; j < 2; j++) { for (;;) { fs.push(() => j); continue outer; } }
        \\print(fs.map((f) => f()).join());
        \\const log = [];
        \\const p = new Proxy({ x: 1 }, { has: (t, k) => k === "x", deleteProperty(t, k) { log.push("del:" + k); return false; } });
        \\with (p) { log.push(delete x); }
        \\print(log.join());
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\print(message(() => { with (null) {} }), "|", message(() => { const { a } = null; }));
        \\print(BigInt.asUintN(65, -2n), BigInt.asUintN(129, -2n) === 2n ** 129n - 2n);
        \\const a = new BigInt64Array(new SharedArrayBuffer(8)); Atomics.store(a, 0, 2n ** 64n + 1n); print(a[0]);
        \\print((-7n) >> 1n, (-(2n ** 128n) + 1n) >> 64n, BigInt("0x" + "f".repeat(40)).toString(16).length, (255n).toString(2));
        \\print((12n).toLocaleString(), message(() => (1n).toString(37)), "|", message(() => JSON.stringify(1n)));
    ,
        \\0,1,2,0,1
        \\del:x,false
        \\TypeError:cannot convert undefined or null to object | TypeError:cannot convert undefined or null to object
        \\36893488147419103230n true
        \\1n
        \\-4n -18446744073709551616n 40 11111111
        \\12 RangeError:radix must be between 2 and 36 | TypeError:BigInt value can't be serialized in JSON
        \\
    );
}

test "Array and RegExp review regressions" {
    try helpers.expectPrints(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\const cyclic = [1]; cyclic.push(cyclic);
        \\print(message(() => cyclic.flat(Infinity)));
        \\const log = [];
        \\print(message(() => Array.prototype.with.call({ length: 2 ** 32 }, { valueOf() { log.push("valueOf"); return 0; } }, 0)), log.join());
        \\print(message(() => [1].sort(1)), "|", message(() => [1].flatMap(1)), "|", message(() => [1, 2].with(2, 0)));
        \\print(message(() => Array.prototype.push.call({ length: 2 ** 53 - 1 }, 1)));
        \\const re = (source, flags) => message(() => new RegExp(source, flags));
        \\print(re("(?<a>x)|(?<a>y)"), re("(?:(?<a>x)|b)(?<a>c)"), re("(?<a>x)(?:y|(?<a>z))"), re("(?<a>x)" + "|x".repeat(256) + "|(?<a>y)"));
        \\print(re("[\\!\\&\\~]", "v"), re("[\\!]", "u"));
        \\print(re("[^\\q{ab}--\\q{ab}]", "v"), re("[^\\q{a|b}--\\q{a}]", "v"));
        \\print(re("(a)".repeat(300)), "|", re("a", "gg"));
        \\const detached = new ArrayBuffer(8); detached.transfer();
        \\print(message(() => ArrayBuffer.prototype.slice.call({})), "|", message(() => detached.slice()), "|", message(() => new ArrayBuffer(8, { maxByteLength: 16 }).resize(32)));
        \\const buffer = new ArrayBuffer(8); buffer.constructor = { [Symbol.species]: function () { return buffer; } };
        \\print(message(() => buffer.slice()), "|", message(() => new Uint8Array(4).set([1], -1)), "|", message(() => new Uint8Array(4).set()));
        \\print(message(() => new DataView(new ArrayBuffer(4), 5)), "|", message(() => Array.prototype.join.call(null)));
    ,
        \\InternalError:stack overflow
        \\RangeError:invalid array length valueOf
        \\TypeError:not a function | TypeError:not a function | RangeError:invalid array index
        \\TypeError:array length would exceed 2^53 - 1
        \\ok SyntaxError:invalid regular expression SyntaxError:invalid regular expression ok
        \\ok SyntaxError:invalid regular expression
        \\SyntaxError:invalid regular expression ok
        \\SyntaxError:regular expression is too complex | SyntaxError:invalid regular expression flags
        \\TypeError:method called on incompatible receiver | TypeError:ArrayBuffer is detached | RangeError:invalid array buffer length
        \\TypeError:species constructor returned an incompatible object | RangeError:offset is out of bounds | TypeError:cannot convert undefined or null to object
        \\RangeError:offset is out of bounds | TypeError:cannot convert undefined or null to object
        \\
    );
}

test "Await delivers PromiseResolve throws to the awaiting frame" {
    try helpers.expectPrints(
        \\const poisoned = Promise.resolve();
        \\Object.defineProperty(poisoned, "constructor", { get() { throw new Error("cg"); } });
        \\async function f() { try { await poisoned; } catch (e) { print("caught " + e.message); } return "ok"; }
        \\f().then((v) => print("resolved " + v), (e) => print("rejected " + e.message));
        \\async function loop() { let n = 0; while (n < 3) { try { await poisoned; } catch { n++; } } return n; }
        \\loop().then((n) => print("loop " + n));
        \\const message = (g) => { try { g(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\print(message(() => Promise.all.call(function (ex) { ex(() => {}, () => {}); ex(() => {}, () => {}); }, [])));
        \\print(message(() => Promise.withResolvers.call(function (ex) { ex(1, 2); })));
    ,
        \\caught cg
        \\TypeError:promise capability executor already called
        \\TypeError:promise resolve or reject function is not callable
        \\resolved ok
        \\loop 3
        \\
    );

    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();
    const result = try js.evalModule(
        \\const poisoned = Promise.resolve();
        \\Object.defineProperty(poisoned, "constructor", { get() { throw new Error("cg"); } });
        \\let caught = "";
        \\try { await poisoned; } catch (e) { caught = e.message; }
        \\assert.sameValue(caught, "cg");
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "String review regressions" {
    try helpers.expectPrints(
        \\let s = "";
        \\for (let i = 0; i < 20000; i++) s = (i & 1) ? s + String.fromCharCode(98 + i % 20) : "é" + s;
        \\let h = 0;
        \\for (let j = 0; j < s.length; j++) h = (h * 31 + s.charCodeAt(j)) | 0;
        \\print(s.length, h, s.slice(0, 3), s.slice(-3));
        \\try { eval("`${1}`;\n\"x\".concat(" + "1,".repeat(65533) + "1);"); } catch (e) { print(e.name + ":" + e.message); }
    ,
        \\20000 332754192 ééé qsu
        \\SyntaxError:stack overflow
        \\
    );
}

test "Iterator, Number and exponent review regressions" {
    try helpers.expectPrints(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\const log = [];
        \\const source = () => ({ __proto__: Iterator.prototype, next() { log.push("next"); return { done: false, value: 1 }; }, return() { log.push("return"); return {}; } });
        \\print(message(() => source().flatMap(() => "ab").next()), log.join());
        \\log.length = 0;
        \\print(message(() => source().flatMap(() => ({ [Symbol.iterator]() { return { next() { throw new Error("inner"); } }; } })).next()), log.join());
        \\function* g() { yield it.next(); } const it = g();
        \\print(message(() => it.next()), "|", message(() => Iterator.from(1)), "|", message(() => { for (const x of { [Symbol.iterator]() { return { next() { return { done: false }; }, return() { return 1; } }; } }) break; }));
        \\print(message(() => Number.prototype.valueOf.call("x")), Math.pow(10, 308) === 1e308, 10 ** -300 === 1e-300, (-8) ** (1 / 3), 1 ** Infinity);
        \\print(message(() => eval("(async function () { await 2 ** 3; })")), eval("var await = 3; await ** 2"));
    ,
        \\TypeError:value is not iterable next,return
        \\Error:inner next,return
        \\TypeError:cannot invoke a running generator | TypeError:value is not iterable | TypeError:iterator must return an object
        \\TypeError:not a number true true NaN NaN
        \\SyntaxError:expected ';', got '**' 9
        \\
    );
}

test "destructuring, Object and parser message review regressions" {
    try helpers.expectPrints(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\print(JSON.stringify({ ..."ab", x: 1 }), JSON.stringify({ ...5, ...true }));
        \\var y; [(y) = function () {}] = []; var z; ({ a: (z) = function () {} } = {});
        \\print(JSON.stringify(y.name), JSON.stringify(z.name));
        \\print(Reflect.get({ undefined: 7 }), Reflect.has({ undefined: 1 }), Reflect.deleteProperty({}), message(() => Reflect.get()));
        \\const log = [];
        \\const p = new Proxy({ a: 1 }, { isExtensible(t) { log.push("ie"); return Reflect.isExtensible(t); }, ownKeys(t) { log.push("keys"); return Reflect.ownKeys(t); } });
        \\print(Object.isFrozen(p), log.join());
        \\print(message(() => Object.defineProperty({}, "a", { get: 1 })), "|", message(() => Object.defineProperty({}, "a", { get() {}, value: 1 })));
        \\print(message(() => Symbol.keyFor("x")), "|", message(() => (function () { "use strict"; }).caller));
        \\for (const src of ["let q; let q;", "L: L: ;", "(function (x = 1, x) {})"]) print(message(() => eval(src)));
    ,
        \\{"0":"a","1":"b","x":1} {}
        \\"" ""
        \\7 true true TypeError:not an object
        \\false ie
        \\TypeError:getter or setter is not a function | TypeError:cannot have a getter or setter and a value or writable
        \\TypeError:not a symbol | TypeError:'caller', 'callee' and 'arguments' are restricted in this context
        \\SyntaxError:redeclaration of 'q'
        \\SyntaxError:duplicate label 'L'
        \\SyntaxError:duplicate parameter 'x'
        \\
    );
}

test "shortened branches never fuse an operand byte that looks like lt/eq" {
    // Local slots 161 (op.lt) and 167 (op.eq) put the opcode's byte value in
    // the get_loc8 operand right before a wide if_false that layout shrinks.
    try helpers.expectPrints(
        \\for (const slot of [161, 167]) {
        \\  const names = Array.from({ length: slot + 2 }, (_, i) => "v" + i);
        \\  const body = "var a, " + names.map((n) => n + " = 1").join(", ") + ";\n" +
        \\    "if (v" + (slot - 1) + ") { " + "a = 1; ".repeat(20) + "return 'taken'; } return 'NOT taken';";
        \\  print(slot, Function(body)());
        \\}
    ,
        \\161 taken
        \\167 taken
        \\
    );
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn tzset() void;

test "Date local time resolves DST transitions and second-precision offsets" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    // A calendar sweep, not a GC test: 70k Date objects under stress take minutes.
    if (core.gc.forensics.stressing()) return error.SkipZigTest;
    const saved = std.c.getenv("TZ");
    var saved_copy: [256]u8 = undefined;
    const saved_z: ?[:0]const u8 = if (saved) |value| blk: {
        const text = std.mem.span(value);
        if (text.len >= saved_copy.len) return error.SkipZigTest;
        @memcpy(saved_copy[0..text.len], text);
        saved_copy[text.len] = 0;
        break :blk saved_copy[0..text.len :0];
    } else null;
    defer {
        if (saved_z) |value| _ = setenv("TZ", value.ptr, 1) else _ = unsetenv("TZ");
        tzset();
    }
    const cases = [_]struct { zone: [:0]const u8, expected: []const u8 }{
        .{ .zone = "America/New_York", .expected = "3:0 2:0 true -5364644638000\n" },
        .{ .zone = "Australia/Lord_Howe", .expected = "1:59 2:45 -660 true\n" },
    };
    for (cases) |case| {
        _ = setenv("TZ", case.zone.ptr, 1);
        tzset();
        const source = if (std.mem.eql(u8, case.zone, "America/New_York"))
            \\const hm = (d) => d.getHours() + ":" + d.getMinutes();
            \\let roundTrip = true;
            \\for (let t = Date.UTC(2020, 0, 1); t < Date.UTC(2021, 0, 1); t += 15 * 60000) {
            \\  const d = new Date(t);
            \\  const back = new Date(d.getFullYear(), d.getMonth(), d.getDate(), d.getHours(), d.getMinutes());
            \\  if (hm(back) !== hm(d) || back.getTime() > t) roundTrip = false;
            \\}
            \\print(hm(new Date(2020, 2, 8, 3, 0)), hm(new Date(2020, 10, 1, 2, 0)), roundTrip, new Date(1800, 0, 1).getTime());
        else
            \\const hm = (d) => d.getHours() + ":" + d.getMinutes();
            \\let roundTrip = true;
            \\for (let t = Date.UTC(2020, 0, 1); t < Date.UTC(2021, 0, 1); t += 15 * 60000) {
            \\  const d = new Date(t);
            \\  const back = new Date(d.getFullYear(), d.getMonth(), d.getDate(), d.getHours(), d.getMinutes());
            \\  if (hm(back) !== hm(d) || back.getTime() > t) roundTrip = false;
            \\}
            \\const gap = new Date(2020, 9, 4, 2, 15);
            \\print(hm(new Date(2020, 9, 4, 1, 59)), hm(gap), gap.getTimezoneOffset(), roundTrip);
        ;
        try helpers.expectPrints(source, case.expected);
    }
}

test "Date.parse trims white space and Atomics/buffer review regressions" {
    try helpers.expectPrints(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\print(new Date(Date.parse("\t2020-06-15")).toISOString(), new Date(Date.parse("2020-06-15 ")).toISOString(), new Date(Date.parse(".2020-06-15Z")).getUTCFullYear());
        \\print(message(() => Date.prototype.toJSON.call({ valueOf() { return 1; } })));
        \\const b = new ArrayBuffer(16, { maxByteLength: 32 }); const a = new Int32Array(b, 8); b.resize(4);
        \\let converted = false;
        \\print(message(() => Atomics.load(a, { valueOf() { converted = true; return 0; } })), converted);
        \\const b2 = new ArrayBuffer(16, { maxByteLength: 32 }); const a2 = new Int32Array(b2);
        \\print(message(() => Atomics.store(a2, 2, { valueOf() { b2.resize(4); return 1; } })));
        \\print(Object.getPrototypeOf(Atomics.waitAsync(new Int32Array(new SharedArrayBuffer(4)), 0, 1)) === Object.prototype);
        \\print(message(() => new ArrayBuffer(2 ** 40)));
    ,
        \\2020-06-15T00:00:00.000Z 2020-06-15T00:00:00.000Z 2020
        \\TypeError:not a function
        \\TypeError:TypedArray is out of bounds false
        \\RangeError:invalid array index
        \\true
        \\RangeError:invalid array buffer length
        \\
    );
}

test "Error stack, URI and microtask review regressions" {
    try helpers.expectPrints(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\const d = Object.getOwnPropertyDescriptor(Error.prototype, "stack");
        \\print(message(() => d.get.call(1)), "|", message(() => { new Error().stack = 1; }), "|", message(() => { Error.prototype.stack = "s"; }));
        \\print(message(() => decodeURIComponent("%F5%80%80%80")), "|", message(() => decodeURIComponent("%F0%80%80%AF")), decodeURIComponent("%F0%9F%98%80").length);
        \\function deep(n) { return n ? deep(n - 1) : new Error("x"); }
        \\const e = deep(5000);
        \\print(e.stack.split("\n").length <= 11, /deep/.test(e.stack));
        \\queueMicrotask(function () { "use strict"; print(this === undefined); });
    ,
        \\TypeError:not an object | TypeError:not a string | TypeError:cannot set stack on Error.prototype
        \\URIError:malformed UTF-8 | URIError:malformed UTF-8 2
        \\true true
        \\true
        \\
    );
}

test "primitive receivers and argument list review regressions" {
    try helpers.expectPrintsFresh(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\String.prototype[5] = "P5"; Object.prototype[7] = "O7";
        \\print("ab"[5], ""[5], "ab"[7], "ab"[1]);
        \\delete String.prototype[5]; delete Object.prototype[7];
        \\print(Object.getOwnPropertyDescriptor(String.prototype, "length").configurable, message(() => Object.defineProperty(String.prototype, "length", { value: 1 })));
        \\Object.defineProperty(String.prototype, "kind", { get() { "use strict"; return typeof this; }, configurable: true });
        \\var { kind } = "x"; let seen; ({ kind: seen } = "y");
        \\print(kind, seen, message(() => { var { kind } = null; }));
        \\print(Object.prototype.isPrototypeOf.call(1, {}), message(() => Object.prototype.isPrototypeOf.call(undefined, {})));
        \\print(message(() => Reflect.apply(Math.max, null)), "|", message(() => Reflect.construct(Object, 1)));
    ,
        \\P5 P5 O7 b
        \\false TypeError:cannot redefine property
        \\string string TypeError:cannot convert undefined or null to object
        \\false TypeError:cannot convert undefined or null to object
        \\TypeError:argument list must be an object | TypeError:argument list must be an object
        \\
    );
}

test "RegExp API layer review regressions" {
    try helpers.expectPrints(
        \\const log = [];
        \\const result = (index) => new Proxy(Object.assign(["a"], { index, groups: undefined }), { get(t, k, r) { if (typeof k === "string") log.push(k); return Reflect.get(t, k, r); } });
        \\const re = /a/g; let n = 0;
        \\re.exec = function () { log.push("exec"); return n++ < 2 ? result(0) : null; };
        \\const calls = [];
        \\print(re[Symbol.replace]("aa", (m, i) => { calls.push(i); return "X"; }), calls.join(), log.slice(0, 5).join());
        \\const order = [];
        \\const P = { toString() { order.push("p"); return "a"; } };
        \\const NT = function () {}.bind(); Object.defineProperty(NT, "prototype", { get() { order.push("proto"); return RegExp.prototype; } });
        \\Reflect.construct(RegExp, [P], NT);
        \\const falsy = /a/gi; falsy[Symbol.match] = 0;
        \\print(order.join(), String(RegExp(falsy)), String(new RegExp({ [Symbol.match]: true, source: { toString() { return "ab"; } }, flags: "g" })));
    ,
        \\Xa 0,0 exec,0,exec,0,exec
        \\proto,p /a/gi /ab/g
        \\
    );
}

test "directive prologue, strictness boundary and TypedArray iterator review regressions" {
    try helpers.expectPrints(
        \\const run = (src) => { try { return String(eval(src)); } catch (e) { return e.name + ":" + e.message; } };
        \\print(run("'a'\n.length"), run("'x'\n+1"), run("'x'\n[0]"), run("'use strict'\n+1; var o = {}; with (o) {} 'sloppy'"));
        \\print(run("function f() { 'use strict'; }\n010"), run("class K {}\n010"), run("'use strict'; function g() {}\n010"));
        \\print(run("var a; for ([a] = [9] of [[1]]);"), run("'use strict'; with ({}) {}"));
        \\let i = 0;
        \\const it = { [Symbol.iterator]() { return { next() { return i++ < 2 ? { value: i, done: 0 } : { done: 1 }; } }; } };
        \\print(Int8Array.from(it).join());
        \\const closed = [];
        \\const bad = { [Symbol.iterator]() { return { next() { throw new Error("boom"); }, return() { closed.push("return"); return {}; } }; } };
        \\print(run("new Int8Array(bad)"), run("Int8Array.from(bad)"), closed.length);
    ,
        \\1 x1 x sloppy
        \\8 8 SyntaxError:octal literals are not allowed in strict mode
        \\SyntaxError:invalid left-hand side in for-in/of SyntaxError:'with' is not allowed in strict mode
        \\1,2
        \\Error:boom Error:boom 0
        \\
    );
}

test "JSON source records, revoked IsArray and eval shadowing review regressions" {
    try helpers.expectPrints(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\const seen = [];
        \\JSON.parse('{"a":1,"a":2}', function (k, v, c) { if (k === "a") seen.push(c.source); return v; });
        \\const { proxy, revoke } = Proxy.revocable([], {}); revoke();
        \\print(seen.join(), message(() => Array.isArray(proxy)));
        \\print((function nf() { eval("var nf = 1"); return nf; })(), (function nf() { eval("var nf"); return typeof nf; })());
        \\print((function nf() { var g = () => nf; eval("var nf = 3"); return g(); })(), (function nf() { eval("var nf = 1"); nf = 5; return eval("nf"); })());
        \\print((function nf() { return typeof nf; })(), (function nf() { "use strict"; return typeof nf; })());
        \\print(message(() => eval("class K { x = arguments; }")));
    ,
        \\2 TypeError:revoked proxy
        \\1 undefined
        \\3 5
        \\function function
        \\SyntaxError:'arguments' is not allowed in class field initializer or static initialization block
        \\
    );
}

test "TypedArray exotic methods through Reflect/Proxy, IteratorClose and SpeciesConstructor review regressions" {
    try helpers.expectPrintsFresh(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\const ta = new Int8Array(2); const p = new Proxy(ta, {});
        \\Object.prototype["1.5"] = "P"; Object.prototype[5] = "P";
        \\print(Reflect.deleteProperty(ta, "1"), delete p[0], String(Reflect.get(ta, "1.5")), String(p[5]), Reflect.set(p, "1.5", 1));
        \\delete Object.prototype["1.5"]; delete Object.prototype[5];
        \\print(Reflect.defineProperty(p, "0", { value: 5 }), ta[0], Reflect.defineProperty(p, "5", { value: 1 }), Reflect.ownKeys(ta).join());
        \\print(message(() => Iterator.prototype.every.call({ next() { return { done: false, value: 1 }; }, return() { return 1; } }, () => false)));
        \\print(message(() => Array.from({ [Symbol.iterator]() { return { next() { return { done: false, value: 1 }; }, return() { throw new Error("RET"); } }; } }, () => { throw new Error("MAP"); })));
        \\const ab = new ArrayBuffer(8); ab.constructor = undefined;
        \\const saved = globalThis.ArrayBuffer; globalThis.ArrayBuffer = function () { return new saved(1); };
        \\print(ab.slice(0, 4).byteLength); globalThis.ArrayBuffer = saved;
        \\const pr = Promise.resolve(); pr.constructor = { [Symbol.species]: 1 };
        \\print(message(() => pr.then()));
    ,
        \\false false undefined undefined true
        \\true 5 false 0,1
        \\TypeError:iterator must return an object
        \\Error:MAP
        \\4
        \\TypeError:not a constructor
        \\
    );
}

test "generator resume legs share the executing guard and brand check" {
    try helpers.expectPrints(
        \\const message = (f) => { try { f(); return "ok"; } catch (e) { return e.name + ":" + e.message; } };
        \\let it; const seen = [];
        \\function* g() { try { yield; } catch (e) { seen.push(message(() => it.next()), message(() => it.throw(1)), message(() => it.return())); } }
        \\it = g(); it.next(); it.throw(0); print(seen.join(" | "));
        \\const G = Object.getPrototypeOf(function* () {}).prototype;
        \\let ran = false; async function* ag() { ran = true; }
        \\print(message(() => G.next.call(ag())), message(() => G.return.call(1)), message(() => G.throw.call({})), ran);
        \\const RI = Object.getPrototypeOf(/a/g[Symbol.matchAll]("a"));
        \\print(message(() => RI.next.call((function* () { yield 1; })())));
        \\function* y() { try { yield 1; } catch (e) { yield* [5, 6]; } }
        \\const i2 = y(); i2.next(); print(JSON.stringify(i2.throw(0)), JSON.stringify(i2.next()));
        \\Object.getPrototypeOf(async function* () {}).prototype.next.call({}).catch((e) => print(e.name + ":" + e.message));
    ,
        \\TypeError:cannot invoke a running generator | TypeError:cannot invoke a running generator | TypeError:cannot invoke a running generator
        \\TypeError:not a generator TypeError:not a generator TypeError:not a generator false
        \\TypeError:next called on incompatible receiver
        \\{"value":5,"done":false} {"value":6,"done":false}
        \\TypeError:not a generator
        \\
    );
}

test "labelled break out of for await and using in switch clauses review regressions" {
    try helpers.expectPrints(
        \\async function f() {
        \\  const r = [];
        \\  l: for await (const a of [1, 2]) { r.push(a); break l; }
        \\  x: for await (const a of [1]) { for (const b of [1]) { break x; } }
        \\  y: for await (const a of [1]) { try { break y; } finally { r.push("fin"); } }
        \\  z: for await (const a of [1]) { switch (a) { case 1: break z; } }
        \\  let closed = 0;
        \\  const it = { [Symbol.asyncIterator]() { return { next() { return Promise.resolve({ done: false, value: 1 }); }, return() { closed++; return {}; } }; } };
        \\  w: for await (const a of it) break w;
        \\  return r.join() + " closed=" + closed;
        \\}
        \\f().then(print, (e) => print("ERR", e));
        \\for (const src of ["switch (0) { case 0: using x = null; }", "async function g() { switch (0) { default: await using x = null; } }", "switch (0) { case 0: { using x = null; } }"]) {
        \\  try { new Function(src); print("ok"); } catch (e) { print(e.name + ": " + e.message); }
        \\}
    ,
        \\SyntaxError: using declaration is not allowed directly in a switch clause
        \\SyntaxError: using declaration is not allowed directly in a switch clause
        \\ok
        \\1,fin closed=1
        \\
    );
}

test "AsyncGenerator return settles synchronously when PromiseResolve throws" {
    try helpers.expectPrints(
        \\const P = Promise.resolve(1);
        \\Object.defineProperty(P, "constructor", { get() { throw new Error("ctor"); } });
        \\const it = (async function* () {})();
        \\it.return(P).then(null, (e) => print("return rejected: " + e.message));
        \\it.next().then(() => print("next resolved"));
        \\Promise.resolve().then(() => print("tick1"));
    ,
        \\return rejected: ctor
        \\next resolved
        \\tick1
        \\
    );
}

test "Math.acosh below one and Math.sumPrecise cancelling to zero" {
    try helpers.expectPrints(
        \\print(Math.acosh(-1e5), Math.acosh(-65536), Math.acosh(-44400.882720947266), Math.acosh(0.5), Math.acosh(1));
        \\print(Object.is(Math.sumPrecise([-0, 1, -1]), 0), Object.is(Math.sumPrecise([1, -1, -0]), 0), Object.is(Math.sumPrecise([-0, -0]), -0));
        \\print(Object.is(Math.trunc(-0.5), -0), Math.trunc(-4.7), Math.trunc(4.7), Math.trunc(-Infinity));
    ,
        \\NaN NaN NaN NaN 0
        \\true true true
        \\true -4 4 -Infinity
        \\
    );
}

test "restricted caller/arguments lookup, catch completion, and key collection review regressions" {
    try helpers.expectPrints(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\print(message(() => (function () { "use strict"; }).caller), message(() => (function () {}).caller));
        \\const savedCaller = Object.getOwnPropertyDescriptor(Function.prototype, "caller");
        \\Object.defineProperty(Function.prototype, "caller", { get() { return "G"; }, configurable: true });
        \\const strictFn = function () { "use strict"; };
        \\print(message(() => strictFn.caller), message(() => (() => 1).caller), message(() => Reflect.get(strictFn, "caller")));
        \\Object.defineProperty(Function.prototype, "caller", savedCaller);
        \\Object.setPrototypeOf(strictFn, null); print(message(() => strictFn.caller));
        \\print(eval("try { 15; throw 0 } catch (e) {}"), eval("1; try { try { 2; throw 0 } finally { } } catch (e) {}"), eval("1; try { 2 } finally { 3 }"), eval("try { throw 0 } catch (e) { 7 }"));
        \\class B {} class D extends B { constructor() { const a = () => super(); a(); a(); } }
        \\print(message(() => new D()), message(() => +{ [Symbol.toPrimitive]() { return {}; } }), message(() => `${{ toString() { return {}; }, valueOf() { return {}; } }}`));
        \\print(message(() => Object.getOwnPropertyDescriptors(null)), message(() => Date.prototype[Symbol.toPrimitive].call({ toString: null, valueOf: null }, "number")));
        \\const ta = new Uint8Array(2); ta.x = 1; ta[Symbol.iterator] = 1;
        \\print(Reflect.ownKeys(ta).map(String).join(), Object.keys(new Array(3).fill(0)).join());
        \\const o = {}; for (let i = 0; i < 20; i++) o["k" + i] = i; let n = 0; for (const k in o) n++; print(n);
    ,
        \\TypeError:'caller', 'callee' and 'arguments' are restricted in this context undefined
        \\G G G
        \\undefined
        \\undefined undefined 2 7
        \\ReferenceError:'this' can be initialized only once TypeError:Symbol.toPrimitive must return a primitive value TypeError:cannot convert object to primitive value
        \\TypeError:cannot convert undefined or null to object TypeError:cannot convert object to primitive value
        \\0,1,x,Symbol(Symbol.iterator) 0,1,2
        \\20
        \\
    );
}

test "Array.prototype.slice defers an oversized length to ArraySpeciesCreate" {
    try helpers.expectPrints(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\let species = 0;
        \\const plain = { length: 2 ** 32 + 1, constructor: { get [Symbol.species]() { species++; return function () { return []; }; } } };
        \\print(message(() => Array.prototype.slice.call(plain)), species);
        \\let calls = 0;
        \\const Species = function () { calls++; throw new Error("species"); };
        \\const proxy = new Proxy([], {
        \\    get(target, key, receiver) {
        \\        if (key === "length") return 2 ** 32 + 1;
        \\        if (key === "constructor") return { [Symbol.species]: Species };
        \\        return Reflect.get(target, key, receiver);
        \\    },
        \\});
        \\print(message(() => Array.prototype.slice.call(proxy)), calls);
        \\print(message(() => new Array(-1)), message(() => new Array(2 ** 32)));
    ,
        \\RangeError:invalid array length 0
        \\Error:species 1
        \\RangeError:invalid array length RangeError:invalid array length
        \\
    );
}

test "Array.from lengths, sparse backward walks, sort order and generic splice review regressions" {
    try helpers.expectPrintsFresh(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\let seen; function C(n) { seen = n; throw 0; }
        \\message(() => Array.from.call(C, { length: 2 ** 31 })); print(seen);
        \\message(() => Array.from.call(C, { length: 2 ** 32 })); print(seen);
        \\print(message(() => Array.from({ length: 2 ** 32 })));
        \\const a = [1, 2, 3, 4];
        \\print(message(() => a.fill(9, 0, { valueOf() { a.length = 1; Object.defineProperty(a, "length", { writable: false }); return 4; } })), a.length);
        \\const o = { length: 2 ** 32 + 1 }; Object.defineProperty(o, 3, { get() { return "ok"; } });
        \\print(Array.prototype.reduceRight.call(o, (acc, v) => acc + v, ""));
        \\const d = { length: 2 ** 32 + 1, 1: "b", 2: "c", 3: "d" };
        \\print(Array.prototype.reduceRight.call(d, (acc, v, i) => { delete d[1]; return acc + v + i; }, ""));
        \\Object.prototype[2] = "P";
        \\print(Array.prototype.reduceRight.call({ length: 2 ** 32 + 1, 1: "b" }, (acc, v, i) => acc + v + i, ""));
        \\const b = []; b.length = 2e6; Array.prototype[5] = "x"; print(b.lastIndexOf("x"), b.lastIndexOf("P"));
        \\const u = []; u.length = 2e6; u.unshift("y"); print(Object.hasOwn(u, 6), u[6], Object.hasOwn(u, 3), u[3], u.length);
        \\delete Array.prototype[5]; delete Object.prototype[2];
        \\print(message(() => Array.prototype.reduceRight.call({ length: 2 ** 32 + 1 }, () => 0)));
        \\print(["！", "\u{1F600}", "a"].sort().join(","), ["！", "\u{1F600}"].toSorted().join(","));
        \\print(JSON.stringify(Array.prototype.splice.call({ get length() { return 3; }, set length(v) {}, 0: 1, 1: 2, 2: 3 }, 0, 1)));
        \\print(JSON.stringify(Array.prototype.splice.call({ length() {}, 0: 1 }, 0, 1)));
        \\print(message(() => Array.prototype.splice.call({ get length() { return 2; }, 0: 1, 1: 2 }, 0, 1)));
        \\class S extends Array { static get [Symbol.species]() { return function () { return [1, 2, 3, 4, 5]; }; } }
        \\print(S.from([[9]]).flat().join());
        \\let calls = 0; const ta = new Uint8Array(3); Array.prototype.fill.call(ta, { valueOf() { calls++; return 7; } }); print(calls, ta.join());
        \\print(Array.prototype.fill.call(new Uint8Array(0), Symbol()).length);
    ,
        \\2147483648
        \\4294967296
        \\RangeError:invalid array length
        \\TypeError:property is read-only 1
        \\ok
        \\d3c2
        \\P2b1
        \\5 2
        \\true x true P 2000001
        \\TypeError:empty array
        \\a,😀,！ 😀,！
        \\[1]
        \\[]
        \\TypeError:no setter for property
        \\9,2,3,4,5
        \\3 7,7,7
        \\0
        \\
    );
}

test "Promise finally receiver, async-from-sync return, rejection tracking and AsyncDisposableStack timing" {
    try helpers.expectPrintsFresh(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\Number.prototype.then = function () { return "ok"; };
        \\print(message(() => Promise.prototype.finally.call(1, () => {})), message(() => Promise.prototype.finally.call({})), message(() => Promise.prototype.catch.call({})));
        \\delete Number.prototype.then;
        \\print(message(() => DisposableStack()), message(() => AsyncDisposableStack()));
        \\const ps = []; for (let i = 0; i < 100; i++) ps.push(Promise.reject(i)); for (const p of ps) p.catch(() => {});
        \\const log = [], p = (x) => log.push(x); const a = new AsyncDisposableStack();
        \\a.defer(() => p("second")); a.use({ [Symbol.dispose]() { p("first"); throw "A"; } });
        \\a.disposeAsync().catch((e) => p("a " + e)); p("sync end");
        \\Promise.resolve().then(() => p("t1")).then(() => p("t2")).then(() => p("t3")).then(() => print(log.join("|")));
        \\Promise.allKeyed(1).catch((e) => print("allKeyed", e.name + ":" + e.message));
        \\async function* g(o) { yield* o; }
        \\const it = g({ [Symbol.iterator]() { return { next() { return { value: 1, done: false }; }, return: 1 }; } });
        \\it.next().then(() => it.return(5)).catch((e) => print("return", e.name + ":" + e.message));
    ,
        \\TypeError:not an object TypeError:not a function TypeError:not a function
        \\TypeError:must be called with new TypeError:must be called with new
        \\allKeyed TypeError:not an object
        \\first|sync end|second|t1|t2|a A|t3
        \\return TypeError:not a function
        \\
    );
}

test "parser escaped binding names, class accessor newline, top-level redeclaration, await newline and string append review regressions" {
    try helpers.expectPrints(
        \\const syntax = (src) => { try { new Function(src); return "ok"; } catch (e) { return e.name; } };
        \\print(["var f = function \\u0074his() {}", "function \\u0069f() {}", "function f(\\u0069f) {}", "(function (\\u0065num) {})", "class C { m(\\u0069f) {} }", "try {} catch (\\u0069f) {}"].map(syntax).join());
        \\print(new (eval("(class C { get\nx() { return 1; } static set\ny(v) { C.v = v; } })"))().x);
        \\print(syntax("let a = 1; function a() {}"), syntax("function a() {} var a;"), syntax("let b; { function b() {} }"));
        \\var await = 3, x; eval("await\nx"); print(await, syntax("await\n1"));
        \\let s = ""; for (let i = 0; i < 2000; i++) s = `${s}ab`; let c = ""; for (let i = 0; i < 2000; i++) c = c.concat("ab");
        \\let t = ""; const p = "x".repeat(600); for (let i = 0; i < 50; i++) { t += p; t.charCodeAt(0); t.at(-1); }
        \\print(s.length, s === c, t.length, t.codePointAt(29999));
    ,
        \\SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError
        \\1
        \\SyntaxError ok ok
        \\3 ok
        \\4000 true 30000 120
        \\
    );
}

test "iterator helpers complete on abrupt steps, flatMap return closes both, Iterator.from wrapper results" {
    try helpers.expectPrints(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\var i = 0, L = []; var h = { __proto__: Iterator.prototype, next() { L.push("n"); if (i++ == 1) throw 1; return { done: false, value: i }; } }.map((x) => x);
        \\h.next(); try { h.next(); } catch (e) {} print(JSON.stringify(h.next()), L.join());
        \\var c = Iterator.concat({ [Symbol.iterator]() { throw 1; } }, [7]); try { c.next(); } catch (e) {} print(JSON.stringify(c.next()));
        \\L = []; i = 0;
        \\var o = { __proto__: Iterator.prototype, next() { L.push("n"); return { done: false, value: i++ }; }, return() { L.push("r"); return {}; } };
        \\var inner = { [Symbol.iterator]() { return { next() { L.push("in"); return { done: false, value: 1 }; }, return() { L.push("inR"); throw new RangeError("inner"); } }; } };
        \\var fm = o.flatMap((x) => inner); fm.next(); try { fm.return(); } catch (e) { L.push(e.message); } print(L.join(), JSON.stringify(fm.next()));
        \\var w = Iterator.from({ next() { return 5; }, return() { return 7; } }); print(w.next(), w.return());
        \\print(message(() => Iterator.prototype.map.call(5, (x) => x)), message(() => Iterator.prototype.toArray.call(null)), message(() => [].values().reduce((a, b) => a)));
        \\print(message(() => Iterator.zip(5)), message(() => Iterator.from({ [Symbol.iterator]() { return 5; } })), message(() => Iterator.concat({ [Symbol.iterator]() { return 5; } }).next()));
    ,
        \\{"done":true} n,n
        \\{"done":true}
        \\n,in,inR,r,inner {"done":true}
        \\5 7
        \\TypeError:not an object TypeError:not an object TypeError:reduce of empty iterator with no initial value
        \\TypeError:not an object TypeError:not an object TypeError:not an object
        \\
    );
}

test "RegExp v-mode ClassSetCharacter early errors and linear alternation/lookbehind compile" {
    try helpers.expectPrints(
        \\const r = (p) => { try { new RegExp(p, "v"); return "ok"; } catch (e) { return e.name; } };
        \\print(["[\\q{a-b}]", "[\\q{(}]", "[\\q{]}]", "[\\q{a&&b}]", "[\\q{!!}]", "[a-{]", "[0-[]", "[&-(]", "[$-/]", "[1-|]"].map(r).join());
        \\print(["[\\q{abc|d}]", "[\\q{\\(}]", "[a-z]", "[\\q{a!b}]", "[a-\\{]", "[\\q{}]"].map(r).join(), /[\q{abc|d}]/v.exec("xabc")[0]);
        \\print(["[a&&&]", "[\\w&&&]", "[a&&b&&&]", "[a&&&&]"].map(r).join(), ["[a&&b]", "[a&&\\&]", "[a&&[&]]"].map(r).join());
        \\const alt = new RegExp("a|".repeat(20000) + "b"); print(alt.test("b"), alt.test("c"));
        \\const lb = new RegExp("(?<=" + "a".repeat(20000) + ")b"); print(lb.test("a".repeat(20000) + "b"), lb.test("ab"));
        \\print(JSON.stringify(/(?<=(\d+)(\d+))$/.exec("1053")), JSON.stringify(/(?<=ab|c(d)e)f/.exec("cdef")), JSON.stringify(/(x)|(y)|z/.exec("z")));
    ,
        \\SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError
        \\ok,ok,ok,ok,ok,ok abc
        \\SyntaxError,SyntaxError,SyntaxError,SyntaxError ok,ok,ok
        \\true false
        \\true false
        \\["","1","053"] ["f","d"] ["z",null,null]
        \\
    );
}

test "relational ToPrimitive order, Proxy trap messages, nullish base before key, JSON -0 and private setter-only read" {
    try helpers.expectPrints(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\var l = []; var A = { valueOf() { l.push("A"); return Symbol(); } }, B = { valueOf() { l.push("B"); return 1; } };
        \\try { A < B; } catch (e) { l.push(e.name); } print(l.join(), message(() => Symbol() <= { valueOf() { throw new EvalError("x"); } }));
        \\print(message(() => new (new Proxy({}, {}))()), message(() => new (new Proxy(function () {}, { construct: 5 }))()), message(() => new (new Proxy(function () {}, { construct() { return 1; } }))()));
        \\print(message(() => (new Proxy(function () {}, { apply: 5 }))()), message(() => { (new Proxy({}, { set: 5 })).x = 1; }), message(() => ({ ...new Proxy({ a: 1 }, { getOwnPropertyDescriptor: 5 }) })));
        \\var K = { toString() { l.push("tostr"); return "k"; } }; l = [];
        \\try { delete null[K]; } catch (e) { l.push(e.name); } try { null[K] = 1; } catch (e) { l.push(e.name); } print(l.join());
        \\print(Object.is(JSON.parse("[1.5,-0]")[1], -0), Object.is(JSON.parse('["\\u00e9",-0]')[1], -0), Object.is(JSON.parse("[1.5,-0]", (k, v) => v)[1], -0), Object.is(JSON.parse("-0"), -0), JSON.parse("[1.5,0,-1]").join());
        \\class C { set #s(v) {} m() { return this.#s; } } print(message(() => new C().m()));
    ,
        \\A,B,TypeError EvalError:x
        \\TypeError:not a constructor TypeError:not a function TypeError:not an object
        \\TypeError:not a function TypeError:not a function TypeError:not a function
        \\TypeError,TypeError
        \\true true true true 1.5,0,-1
        \\TypeError:'#s' was defined without a getter
        \\
    );
}

test "TypedArray copyWithin after shrink, content-type checks, transfer prototype and buffer option messages" {
    try helpers.expectPrints(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\const b = new ArrayBuffer(16, { maxByteLength: 32 }); const t = new Uint8Array(b); for (let i = 0; i < 16; i++) t[i] = i;
        \\t.copyWithin(0, -4, { valueOf() { b.resize(8); return 16; } }); print([...t].join());
        \\const c = new Uint8Array(8); c.set([1, 2, 3, 4, 5, 6, 7, 8]); c.copyWithin(1, 0, 4); print(c.join());
        \\print(message(() => new BigInt64Array(0).set(new Uint8Array(0))), message(() => new BigInt64Array(new Float64Array(0))), message(() => new Uint8Array(new BigInt64Array(0))));
        \\class B extends ArrayBuffer {} print(Object.getPrototypeOf(new B(4).transfer()) === ArrayBuffer.prototype, Object.getPrototypeOf(new B(4).transferToFixedLength()) === ArrayBuffer.prototype);
        \\print(message(() => new ArrayBuffer(4, { maxByteLength: 8 }).transfer(16)));
        \\print(message(() => Uint8Array.fromBase64("AA", { alphabet: "x" })), message(() => Uint8Array.fromHex(1)));
        \\const s = new SharedArrayBuffer(0, { maxByteLength: 1 << 20 }); s.grow(4); print(new Uint8Array(s).join());
    ,
        \\0,1,2,3,4,5,6,7
        \\1,1,2,3,4,6,7,8
        \\TypeError:cannot mix BigInt and Number typed arrays TypeError:cannot mix BigInt and Number typed arrays TypeError:cannot mix BigInt and Number typed arrays
        \\true true
        \\RangeError:invalid array buffer length
        \\TypeError:invalid option value TypeError:not a string
        \\0,0,0,0
        \\
    );
}

test "captureStackTrace receivers and proxies and AggregateError iteration" {
    try helpers.expectPrints(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\class AppError extends Error { constructor(m) { super(m); AppError.captureStackTrace(this, AppError); } }
        \\print(message(() => new AppError("x").message), message(() => { const c = Error.captureStackTrace; const o = {}; c(o); return typeof o.stack; }));
        \\const log = []; const p = new Proxy({}, { defineProperty() { log.push("dp"); throw new Error("trap"); } });
        \\print(message(() => Error.captureStackTrace(p)), log.join());
        \\for (const it of [{ [Symbol.iterator]() { return { next: 1 }; } }, { [Symbol.iterator]() { return { next() { return 1; } }; } }]) print(message(() => new AggregateError(it)));
        \\print(JSON.stringify(new AggregateError([1, 2]).errors), Array.isArray(new AggregateError(new Set([3])).errors));
    ,
        \\x string
        \\Error:trap dp
        \\TypeError:not a function
        \\TypeError:iterator must return an object
        \\[1,2] true
        \\
    );
}

test "super through proxies, OrdinarySet own descriptors, proxy invariant messages and scope review regressions" {
    try helpers.expectPrints(
        \\const message = (f) => { try { return String(f()); } catch (e) { return e.name + ":" + e.message; } };
        \\var p = new Proxy({ x: 1 }, { get(t, k, r) { return "proxied " + String(k); } }); var o = { __proto__: { __proto__: p }, m() { return super.x; } }; print(o.m());
        \\var P = new Proxy({}, { set() { return true; } }); var ro = Object.defineProperty({}, "x", { value: 1 }); Object.setPrototypeOf(ro, P);
        \\print((function () { "use strict"; return message(() => { ro.x = 2; }); })(), ro.x);
        \\var Q = new Proxy([], { set() { return true; } }); var a = [1, 2]; Object.setPrototypeOf(a, Q); a.fill(0); print(a.join());
        \\var n = Object.create(null); Reflect.set(n, "__proto__", { a: 1 }); print(Object.getPrototypeOf(n), Object.keys(n).join());
        \\print(message(() => new Proxy(Object.freeze({ x: 1 }), { get() { return 2; } }).x));
        \\var r = Proxy.revocable({ a: 1 }, { ownKeys() { r.revoke(); return ["a"]; } }); print(Reflect.ownKeys(r.proxy).join());
        \\var rf = Proxy.revocable(function () {}, {}); rf.revoke(); print(Function.prototype.toString.call(rf.proxy).includes("native code"));
        \\(function () { var h; { function f() {} h = f; } print(h === f); })();
        \\(function ({ b }) { { function b() {} } print(typeof b); })({ b: 1 });
        \\print(message(() => (function g() { (() => { "use strict"; g = 1; })(); return typeof g; })()), (function g() { (() => { g = 1; })(); return typeof g; })());
        \\try { print(eval("typeof L2")); } catch (e) { print(e.name); } let L2 = 1;
    ,
        \\proxied x
        \\TypeError:'x' is read-only 1
        \\0,0
        \\null __proto__
        \\TypeError:proxy trap result violates an invariant
        \\a
        \\true
        \\true
        \\number
        \\TypeError:'g' is read-only function
        \\ReferenceError
        \\
    );
}

test "scope re-entry after a throw, for-await completion, async-from-sync return value and sync close in async generators" {
    try helpers.expectPrints(
        \\var fs = []; for (var i = 0; i < 2; i++) { try { let v = i; fs.push(() => v); throw 0; } catch (e) {} } print(fs.map((f) => f()).join());
        \\var gs = []; for (var j = 0; j < 2; j++) { try { for (const w of [j]) { gs.push(() => w); throw 0; } } catch (e) {} } print(gs.map((f) => f()).join());
        \\var log = [];
        \\var ai = { [Symbol.asyncIterator]() { return { next() { return Promise.resolve({ done: true }); }, return() { log.push("return"); return {}; } }; } };
        \\(async () => { for await (const v of ai) {} log.push("after"); })();
        \\async function* g1() { yield* { [Symbol.iterator]() { return { next() { return { done: false, value: 1 }; } }; } }; }
        \\(async () => { const it = g1(); await it.next(); log.push(JSON.stringify(await it.return(7))); })();
        \\var sync = { [Symbol.iterator]() { return { next() { return { done: false, value: 1 }; }, return() { log.push("close"); return { then(r) { log.push("THEN"); r(); } }; } }; } };
        \\async function* g2() { for (const v of sync) { return "fr"; } }
        \\(async () => { log.push(JSON.stringify(await g2().next())); })();
        \\(async () => { for (let k = 0; k < 10; k++) await null; print(log.join(" ")); })();
    ,
        \\0,1
        \\0,1
        \\after close {"value":"fr","done":true} {"value":7,"done":true}
        \\
    );
}

test "live enumerability in Object.assign and spread, single-parameter string methods, slice length order and empty copyWithin" {
    try helpers.expectPrints(
        \\print(Object.keys(Object.assign({}, { get a() { delete this.c; return 1; }, c: 3 })).join(), JSON.stringify({ ...{ get a() { Object.defineProperty(this, "c", { enumerable: false }); return 1; }, c: 3 } }));
        \\var proto = { c: "inherited" }; var src = Object.setPrototypeOf({ get a() { delete this.c; return 1; }, c: 3 }, proto); print(JSON.stringify(Object.assign({}, src)));
        \\print("abc".charAt(1.5, Symbol()), "x".repeat(1, Symbol()), "abc".at(-1, Symbol()), "abc".codePointAt(0.5, Symbol()));
        \\var a = [1, 2, 3], log = []; a.constructor = { [Symbol.species]: function () { var t = {}; Object.defineProperty(t, "length", { set(v) { log.push(Object.keys(t).join()); } }); return t; } }; a.slice(0); print(log.join("|"));
        \\var b = new ArrayBuffer(8, { maxByteLength: 16 }), t = new Uint8Array(b, 0, 4); print(t.copyWithin(0, 0, { valueOf() { b.resize(0); return 0; } }) === t);
    ,
        \\a {"a":1}
        \\{"a":1}
        \\b x c 97
        \\0,1,2
        \\true
        \\
    );
}

test "spread call growing a leaf frame's operand stack returns through the general teardown" {
    try helpers.expectPrints(
        \\function f(a) { return a; }
        \\var a1 = [1, 2, 3, 4], a5 = [1, 2, 3, 4, 5, 6, 7, 8, 9];
        \\function g() { return f(...a1); }
        \\var o = { m(a) { return a + 1; } };
        \\function h() { return o.m(...a5); }
        \\function k() { return new Array(...a5).length; }
        \\function rest(...r) { return r.length; }
        \\function r2() { return rest(...a5, ...a5); }
        \\var total = 0; for (var i = 0; i < 50; i++) total += g() + h() + k() + r2();
        \\print(g(), h(), k(), r2(), total);
    ,
        \\1 2 9 18 1500
        \\
    );
}

test "exponent two squares exactly" {
    try helpers.expectPrints(
        \\var a = -466132836; print(a ** 2 === a * a, Math.pow(a, 2) === a * a, Object.is((-0) ** 2, 0));
    ,
        \\true true true
        \\
    );
}

test "parser fuzz regressions: yield/await operands, legacy octal member, let in patterns, early errors" {
    try helpers.expectPrints(
        \\const syntax = (src) => { try { new Function(src); return "ok"; } catch (e) { return e.name; } };
        \\var yield = 2; print(typeof yield, -yield, !yield, void yield, ~yield, yield ** 2);
        \\print(["function* g() { typeof yield; }", "function* g() { delete yield; }", "async function* g() { await yield; }", "function* g() { -yield ** 2; }"].map(syntax).join());
        \\print(017.a, 017 .toString(), 08.5, syntax("017.5"), syntax("017e1"));
        \\print(((a = 1, [let] = [2]) => let)(), (([let], a = 1) => let)([3]), (async => async + 1)(1));
        \\try { throw [4]; } catch ([let]) { print(let); }
        \\print(/\c*/.exec("\\ccc")[0], /a\c.b/.test("a\\cxb"), /\c(a)/.exec("\\ca")[1], /[\c_]/.test("\x1f"), syntax("/\\c(/"), syntax("/\\c{2,1}/"));
        \\print(["function f({ a }) { let a; }", "([a]) => { let a; }", "function f(a, { b }) { const b = 1; }", "try {} catch ({ a }) { let a; }", "try {} catch ({ a }) { var a; }"].map(syntax).join());
        \\print(["(function f({ a }) { let f; })", "function g({ a } = 1) { let arguments; }", "try {} catch (e) { var e; }", "function f({ a }) { function a() {} }"].map(syntax).join());
        \\print(["`${a}` = 1", "`${a}`++", "for (`${a}` of b);", "`a` = 1"].map(syntax).join(), `a${1}b`);
        \\print(["class A { *get x() {} }", "class A { *set x(v) {} }", "class A { async get x() {} }", "class A { static static m() {} }"].map(syntax).join());
        \\class A { *get() { yield 1; } async set() {} static static() { return 5; } }
        \\print([...new A().get()].join(), A.static());
        \\var o = { m() {} }; with (o) { f = undefined; print(f?.(), [, ...[1, 2]].length); }
        \\var c = [1], x; if (1) x = [, ...c]; print((0 ? 1 : [, ...c]).length, x.length, syntax("x = " + "`${".repeat(20000) + "1" + "}`".repeat(20000)));
    ,
        \\number -2 false undefined -3 4
        \\SyntaxError,SyntaxError,SyntaxError,SyntaxError
        \\undefined 15 8.5 SyntaxError SyntaxError
        \\2 3 2
        \\4
        \\\ccc true a true SyntaxError SyntaxError
        \\SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError
        \\ok,ok,ok,ok
        \\SyntaxError,SyntaxError,SyntaxError,SyntaxError a1b
        \\SyntaxError,SyntaxError,SyntaxError,SyntaxError
        \\1 5
        \\undefined 3
        \\2 2 SyntaxError
        \\
    );
}

test "module early errors: var vs lexical names, reserved import bindings, ill-formed export names" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const invalid = [_][]const u8{
        "import a from './x.mjs'; var a;",
        "import a from './x.mjs'; { var a; }",
        "function f() {} var f;",
        "export default function f() {} for (var f;;) break;",
        "let x; { var x; }",
        "import { if } from './x.mjs';",
        "import { \"\\uD83D\" as x } from './x.mjs';",
        "var x; export { x as \"\\uDE00\" };",
    };
    for (invalid) |source| {
        var output_buffer: [64]u8 = undefined;
        var output = std.Io.Writer.fixed(&output_buffer);
        try std.testing.expectError(error.SyntaxError, js.evalModuleGraph(source, &output, "early-error.mjs", std.testing.io, std.testing.allocator, 2048));
    }

    var output_buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    _ = try js.evalModuleGraph(
        \\var v; var v; { function h() {} } var h;
        \\var x = 1; export { x as "\u{1F600}" };
        \\print(typeof h);
    , &output, "early-ok.mjs", std.testing.io, std.testing.allocator, 2048);
    try std.testing.expectEqualStrings("undefined\n", output.buffered());
}

test "for await break, continue and return await the iterator's return() result" {
    try helpers.expectPrints(
        \\var log = [];
        \\const later = (tag) => Promise.resolve().then(() => 0).then(() => { log.push(tag + ":settled"); return {}; });
        \\function mk(tag, ret) { return { [Symbol.asyncIterator]() { return { next() { return Promise.resolve({ value: 1, done: false }); }, return() { log.push(tag + ":return"); return ret(tag); } }; } }; }
        \\(async () => {
        \\  for await (var v of mk("brk", later)) break;
        \\  log.push("after brk");
        \\  try { for await (var v of mk("prim", () => 42)) break; } catch (e) { log.push("prim:" + e.constructor.name); }
        \\  outer: for (var i = 0; i < 1; i++) { for await (var v of mk("cont", later)) continue outer; }
        \\  log.push("after cont");
        \\  async function f() { for await (var v of mk("ret", later)) return 7; }
        \\  log.push("f=" + await f());
        \\  label: { for await (var v of mk("lbl", later)) break label; }
        \\  var n = 0; for await (var v of [1, 2, Promise.resolve(3)]) n += v;
        \\  print(log.join(), n);
        \\})();
    ,
        \\brk:return,brk:settled,after brk,prim:return,prim:TypeError,cont:return,cont:settled,after cont,ret:return,ret:settled,f=7,lbl:return,lbl:settled 6
        \\
    );
}

test "proxy [[Call]] and [[Construct]] are fixed by ProxyCreate and survive revocation" {
    try helpers.expectPrints(
        \\const r = (f) => { try { return String(f()); } catch (e) { return e.constructor.name; } };
        \\var arrow = () => 1, cls = class {}, fn = function () { return 2; }, obj = {};
        \\var P = (t) => new Proxy(t, {});
        \\var rv = Proxy.revocable(fn, {}); rv.revoke();
        \\var rv2 = Proxy.revocable(obj, {}); rv2.revoke();
        \\print([typeof P(arrow), typeof P(obj), typeof P(P(fn)), typeof rv.proxy, typeof rv2.proxy].join());
        \\print([r(() => P(arrow)()), r(() => new (P(arrow))()), r(() => P(cls)()), r(() => typeof new (P(P(cls)))()), r(() => rv.proxy()), r(() => new rv.proxy()), r(() => P(obj)()), r(() => new (P(rv.proxy))())].join());
        \\print([Reflect.construct(Object, [], P(fn)) instanceof Object, r(() => Reflect.construct(Object, [], P(arrow))), r(() => [].map.call([1], P(Math.abs)))].join());
    ,
        \\function,object,function,function,object
        \\1,TypeError,TypeError,object,TypeError,TypeError,TypeError,TypeError
        \\true,TypeError,1
        \\
    );
}

test "Date.parse terminates on long digit runs and BigInt prefixes take no sign or space" {
    try helpers.expectPrints(
        \\const r = (f) => { try { return String(f()); } catch (e) { return e.name; } };
        \\print(["1700000000000", "+1234567890", "x1234567890", "(c) 1234567890", " 1234567890 "].map(Date.parse).join());
        \\print([r(() => BigInt("0x-1")), r(() => BigInt("0x+1")), r(() => BigInt("0b 1")), r(() => BigInt("0o-10")), r(() => BigInt("0x"))].join());
        \\print("0x-1" == -1n, "0x 1" < 18n, r(() => { const a = new BigInt64Array(1); a[0] = "0x-5"; return a[0]; }));
        \\print(BigInt("0x1f"), BigInt(" -12 "), BigInt("0b101"), BigInt("  0o17\n"));
    ,
        \\NaN,NaN,NaN,NaN,NaN
        \\SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError
        \\false false SyntaxError
        \\31n -12n 5n 15n
        \\
    );
}

test "writes to a const in its TDZ throw ReferenceError and closures skip environments past their binding" {
    try helpers.expectPrints(
        \\const r = (f) => { try { f(); return "ok"; } catch (e) { return e.constructor.name; } };
        \\print([r(() => { const y = (y = 1); }), r(() => { (() => { y = 1; })(); const y = 2; }), r(() => { const y = 2; y = 3; }),
        \\  r(() => { const y = 2; (() => { y = 3; })(); }), r(() => { [y] = [1]; const y = 2; }), r(() => { for (y of [1]); const y = 2; }),
        \\  r(() => { class C { m() { C = 1; } } new C().m(); })].join());
        \\var o = { z: 5 }, seen = [];
        \\with (o) { (function () { var z = 1; (function () { String(0); seen.push(z); })(); (function () { String(0); z = 2; seen.push(z); })(); })(); }
        \\function k() { eval("var w = 5"); return eval("(function () { var w = 1; return (function () { String(0); return w; })(); })()"); }
        \\print(seen.join(), o.z, k());
    ,
        \\ReferenceError,ReferenceError,TypeError,TypeError,ReferenceError,ReferenceError,TypeError
        \\1,2 5 1
        \\
    );
}

test "direct eval skips the Annex B hoist of a block function shadowed by an outer let" {
    try helpers.expectPrints(
        \\function g() { { let w = 1; eval("{ function w() {} }"); return typeof w; } }
        \\function h() { let w = 1; eval("{ function w() {} } var q = typeof w;"); return q; }
        \\function m() { eval("{ function w() {} }"); return typeof w; }
        \\function n() { { let w = 1; { eval("if (true) function w() {}"); } } return typeof w; }
        \\function b() { var w = 1; eval("{ function w() {} }"); return typeof w; }
        \\function e() { { let w = 1; try { eval("function w() {}"); } catch (err) { return err.name; } } }
        \\print([g(), h(), m(), n(), b(), e()].join());
    ,
        \\number,number,function,undefined,function,SyntaxError
        \\
    );
}

test "Set through Object.assign, typed-array prototype chains, super keys and builtin tags follow the spec" {
    try helpers.expectPrintsFresh(
        \\const r = (f) => { try { return String(f()); } catch (e) { return e.constructor.name; } };
        \\var hit = 0; var assigned = Object.assign(Object.create(new Proxy({}, { set() { hit++; return true; } })), { a: 1 });
        \\var ta = new Uint8Array(8), log = [];
        \\var mid = Object.create(ta, { 5: { set(v) { log.push(5); } }, 0: { set(v) { log.push(0); } } });
        \\var o = Object.create(mid); o[5] = 1; o[0] = 2;
        \\print(hit, Object.keys(assigned).length, log.join(), Object.keys(o).length);
        \\Object.prototype[0] = "p";
        \\var home = Object.create(new Uint8Array([9]));
        \\var sup = { __proto__: home, m() { return super[0]; } };
        \\var order = []; var target = { __proto__: null, m() { super[{ toString() { order.push("key"); return "k"; } }] = (order.push("rhs"), 1); } };
        \\print(sup.m(), r(() => target.m()), order.join());
        \\delete Object.prototype[0];
        \\class C extends Array { length = 3; }
        \\const t = (x) => Object.prototype.toString.call(x);
        \\print(r(() => new C()), t(Object.setPrototypeOf(new ArrayBuffer(1), null)), t(Object.setPrototypeOf(function* () {}, null)), t(new Proxy(() => 1, {})));
        \\var isProto = Object.prototype.isPrototypeOf; Object.setPrototypeOf(isProto, null);
        \\var frozen = Object.freeze(new Proxy({ a: 1, b: 2 }, { getOwnPropertyDescriptor(t, k) { if (k === "a") delete t.b; return Reflect.getOwnPropertyDescriptor(t, k); } }));
        \\var seen = []; String.prototype.search.call({ toString() { seen.push("toString"); return "x"; } }, { [Symbol.search](s) { seen.push(typeof s); return 0; } });
        \\print(Object.getPrototypeOf(isProto), Object.keys(frozen).join(), seen.join(), [].values().constructor === Iterator);
        \\Object.setPrototypeOf(isProto, Function.prototype);
        \\print(String(Iterator.concat([1])), Iterator.prototype[Symbol.dispose].call({ return() { return 5; } }));
    ,
        \\1 0 5,0 0
        \\9 TypeError rhs,key
        \\TypeError [object Object] [object Function] [object Function]
        \\null a object true
        \\[object Iterator Helper] undefined
        \\
    );
}

test "object model: typed-array fields and receivers, inherited array length, null class heritage, namespace key order" {
    try helpers.expectPrints(
        \\const r = (f) => { try { return String(f()); } catch (e) { return e.constructor.name; } };
        \\class F extends Uint8Array { foo = 5; }
        \\var ta = new Uint8Array(4);
        \\print(r(() => new F(2).foo), Reflect.set({}, "9", 7, ta), Reflect.set({}, "-0", 7, ta), Object.keys(ta).join());
        \\print(Reflect.set({}, "length", { valueOf() { return 2; } }, [1, 2, 3]));
        \\var ro = [1]; Object.defineProperty(ro, "length", { writable: false }); var n = 0;
        \\print(Reflect.set(ro, "length", Symbol()), Reflect.set(ro, "length", { valueOf() { n++; return 1; } }), n);
        \\var o = Object.create(Object.freeze([1, 2])); o.length = 1;
        \\print(o.length, Object.hasOwn(o, "length"), r(() => { "use strict"; var q = Object.create(Object.freeze([1])); q.length = 0; }));
        \\class S extends Uint8Array { m() { super[0] = 5; return this[0]; } }
        \\var t = new Uint8Array(2); Object.defineProperty(t, "length", { value: 7, enumerable: true });
        \\var C = function () {}; C.prototype = null; class A extends C {}
        \\print(new S(2).m(), Reflect.ownKeys(t).join(), Object.getPrototypeOf(A.prototype));
        \\var b = new ArrayBuffer(4), d = new Uint8Array(b); b.transfer();
        \\print(JSON.stringify(Array.prototype.map.call(d, (x) => x)), r(() => d.map((x) => x)));
        \\var arr = [1, 2]; Object.setPrototypeOf(arr, new Proxy(arr, {})); var ks = []; for (var k in arr) ks.push(k);
        \\print(ks.join());
    ,
        \\5 false false 0,1,2,3
        \\true
        \\false false 0
        \\2 false TypeError
        \\5 0,1,length null
        \\[] TypeError
        \\0,1
        \\
    );
}

test "indexOf, includes and sort on huge sparse arrays visit only present indices" {
    try helpers.expectPrintsFresh(
        \\var a = []; a[4294967294] = 7; a[3] = 1;
        \\print(a.indexOf(7), a.includes(7), a.indexOf(1, 4), a.includes(undefined, 4294967290), a.indexOf(9));
        \\Array.prototype[10] = 9; print(a.indexOf(9)); delete Array.prototype[10];
        \\var s = []; s[1e9] = 1; s[5] = 2; s[7] = 0; s.sort();
        \\print(Object.keys(s).join(), s.length);
    ,
        \\4294967294 true -1 true -1
        \\10
        \\0,1,2 1000000001
        \\
    );
}

test "async yield* returns the inner return value as is and routes a rejected return value to throw" {
    try helpers.expectPrints(
        \\var log = [];
        \\const inner = { [Symbol.asyncIterator]() { return { next() { return { value: 1, done: false }; }, return(v) { return { value: Promise.resolve("P"), done: true }; } }; } };
        \\const g = (async function* () { yield* inner; })();
        \\g.next().then(() => g.return(39)).then((r) => log.push(typeof r.value + ":" + (r.value instanceof Promise)));
        \\const h = (async function* () { yield* (function* () { try { yield 1; } catch (e) { log.push("inner caught " + e); yield "x"; } })(); })();
        \\h.next().then(() => h.return(Promise.reject("R"))).then((r) => log.push("ret " + r.value + " " + r.done), (e) => log.push("ret err " + e));
        \\let n = 0; (function fin() { if (n++ < 20) queueMicrotask(fin); else print(log.join("|")); })();
    ,
        \\inner caught R|object:true|ret x false
        \\
    );
}

test "TypeScript computed signatures, namespace object aliasing and shadowing, enum folding" {
    try helpers.expectPrints(
        \\class C { [Symbol.iterator](): Iterator<number>; [Symbol.iterator]() { return [1, 2][Symbol.iterator](); } }
        \\class D { ["m"](x: string): void; ["m"](x: any) { return typeof x; } static ["s"](): number; static ["s"]() { return 3; } ["x"]?(): void; }
        \\abstract class A { abstract [Symbol.toPrimitive]: number; abstract ["k"](): void; ["z"] = 1; }
        \\class B extends A { k() {} }
        \\print([...new C()].join(), new D().m(1), D.s(), "x" in new D(), JSON.stringify(Object.keys(new B())));
        \\namespace N { export const a = 1; export function f(N: number) { return N + a; } export function g({ a }: { a: number }) { return a; } export const h = function a() { return typeof a; }; }
        \\namespace Foo { export class Foo { x = 1; } }
        \\namespace M { export const M = 4; }
        \\namespace P { export const x = 1; }
        \\namespace P { const x = 2; export const y = x; }
        \\print(N.f(10), N.g({ a: 7 }), N.h(), new Foo.Foo().x, M.M, P.y);
        \\enum E { X = "a" + 1, N = NaN, K = E["N"] }
        \\let arr: Array<<T>() => T> = [];
        \\print(JSON.stringify(E), arr.length);
    ,
        \\1,2 number 3 false ["z"]
        \\11 7 function 1 4 2
        \\{"X":"a1","N":null,"NaN":"K","K":null} 0
        \\
    );
}

test "TypeScript keyword types, non-null after assertions, enum members and block enums" {
    try helpers.expectPrintsTs(
        \\let a: any = 1, b: any = 2;
        \\print(a as number < 5, a satisfies any < b, a as number!);
        \\class K<T> { v = 1; }
        \\print(new K!<number>().v);
        \\let f = (x: number)
        \\  : number => x + 1;
        \\print(f(1));
        \\namespace O { export namespace I { export const w = 1; } }
        \\namespace O { export import J = I; export const t = J.w; }
        \\print(O.t);
        \\let E = 0;
        \\{ enum E { Z } }
        \\print(E);
        \\const k = 5;
        \\enum G { A = k, B }
        \\enum H { Infinity = Math.floor(2.5), D = Infinity | 8 }
        \\enum S { A = "a", C = `x${A}` }
        \\print(G.B, H.D, JSON.stringify(S));
        \\let t: any, o: any = {};
        \\[t as any] = [1]; ({ a: o.p satisfies any } = { a: 2 }); print(t, o.p);
        \\type U = any; const q: any = 4;
        \\print([q<Array<U>> / 2][0]);
        \\namespace NS { export const x = 1; export function f() { function x() { return "local"; } return x(); } export declare let y: number; export function g() { return typeof y; } }
        \\(NS as any).y = 5;
        \\print(NS.f(), NS.g());
    ,
        \\true true 1
        \\1
        \\2
        \\1
        \\0
        \\6 10 {"A":"a","C":"xa"}
        \\1 2
        \\2
        \\local number
        \\
    );
}

test "import with only type specifiers still evaluates the module" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const modules = [_]helpers.MemoryModule{
        .{ .specifier = "./dep.ts", .path = "/fixture/dep.ts", .source = "globalThis.depRan = true; export type T = number;" },
    };
    var host = helpers.MemoryModules{ .modules = &modules };
    var output_buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    _ = try js.evalModuleGraphInMemory(
        \\import { type T } from "./dep.ts";
        \\import type { T as U } from "./missing.ts";
        \\print(globalThis.depRan === true);
    , &output, "/fixture/main.ts", &host, std.testing.allocator);
    try std.testing.expectEqualStrings("true\n", output.buffered());
}

test "TypeScript instantiation expressions before as/satisfies and a parameter named asserts" {
    try helpers.expectPrintsTs(
        \\function f<T>(x?: T) { return 1; }
        \\const g = f<number> as any; const h = f<string> satisfies Function;
        \\function p(asserts: any): asserts is number { return true as any; }
        \\function q(x: any): asserts x is string {}
        \\print(typeof g, typeof h, p(1), typeof q);
    ,
        \\function function true function
        \\
    );
}

test "RegExp Annex B class atoms, brace literals, empty property values, source escaping and astral group names" {
    try helpers.expectPrints(
        \\const r = (f) => { try { return JSON.stringify(f()); } catch (e) { return e.name; } };
        \\print([r(() => /[\c]/i.exec("c")), r(() => /[\c-e]+/.exec("cde\\")), r(() => new RegExp("[\\é]").test("é")), r(() => /[\d-a-z]/.test("m")), r(() => /[\d-a-z]/.test("z"))].join(" "));
        \\print([r(() => new RegExp("a{1,0").exec("a{1,0")), r(() => new RegExp("a{2,1}")), r(() => new RegExp("\\p{L=}", "u")), r(() => /\p{gc=Lu}/u.test("A"))].join(" "));
        \\var m = new RegExp("(?<𝒜>.)").exec("a");
        \\print(String(new RegExp("\\[/]")), m.groups["𝒜"], "a".replace(new RegExp("(?<𝒜>.)"), "[$<𝒜>]"), new RegExp("(a){100000}").test("a".repeat(100000)));
    ,
        \\["c"] ["cde\\"] true false true
        \\["a{1,0"] SyntaxError SyntaxError true
        \\/\[\/]/ a [a] true
        \\
    );
}

test "Set union and symmetricDifference rehash receiver keys a minor moved" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const nursery_enabled = js.runtime.gc.nursery.enabled;
    defer js.runtime.gc.nursery.enabled = nursery_enabled;
    js.runtime.gc.nursery.enabled = true;
    _ = try js.eval(
        \\var objs = [], s = new Set();
        \\for (let i = 0; i < 64; i++) { const o = { i }; objs.push(o); s.add(o); }
    );
    // An exact minor moves the young keys; the receiver's stored hashes stay
    // stale until its next lookup, so the copies must rehash.
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    const result = try js.eval(
        \\const other = { size: 0, has() { return false; }, keys() { return [].values(); } };
        \\const lost = [s.union(other), s.symmetricDifference(other)].map((r) => objs.filter((o) => !r.has(o)).length);
        \\if (lost.join() !== "0,0") throw new Error("copies lost keys: " + lost);
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "repeated WeakRef deref keeps each target once" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    // The list is cleared only when a checkpoint ends, which a script's own
    // loop never reaches; alternating targets used to append per call.
    _ = try js.eval("globalThis.refs = [{}, {}, Symbol('s')].map((t) => new WeakRef(t))");
    const global = try zjs.exec.zjs_vm.contextGlobal(js.context);
    const array = core.value_semantics.objectFromValue(try global.getProperty(try js.runtime.internAtom("refs"))).?;
    js.runtime.microtasks.clearKeptObjects(js.runtime.nativeAllocator());
    for (0..1000) |_| {
        for (0..3) |index| _ = try core.value_semantics.objectFromValue(try array.getProperty(core.Atom.taggedInt(@intCast(index)))).?.weakRefDeref(js.runtime);
    }
    try std.testing.expectEqual(@as(usize, 3), js.runtime.microtasks.weakref_kept_alive.items.len);
    js.runtime.microtasks.clearKeptObjects(js.runtime.nativeAllocator());
}

test "RegExp String Iterator follows its generator shape" {
    try helpers.expectPrints(
        \\const species = (exec) => ({ [Symbol.species]: function () { return { flags: this.flags, lastIndex: 0, exec }; } });
        \\// Non-global: the one match is yielded without reading its [0].
        \\const once = /a/; once.constructor = species(() => ({ get 0() { throw new Error("read"); } }));
        \\print(RegExp.prototype[Symbol.matchAll].call(once, "a").next().done);
        \\// An abrupt completion finishes the iterator.
        \\let calls = 0;
        \\const failing = /a/g; failing.constructor = species(() => { calls++; throw new Error("boom"); });
        \\const it = RegExp.prototype[Symbol.matchAll].call(failing, "a");
        \\try { it.next(); } catch (e) { print(e.message); }
        \\print(it.next().done, calls);
        \\// `next` from inside its own exec finds it running.
        \\let inner = "", count = 0, it2;
        \\const reentrant = /a/g; reentrant.constructor = species(() => { if (count++ === 0) { try { it2.next(); } catch (e) { inner = e.constructor.name; } } return count < 3 ? ["a"] : null; });
        \\it2 = RegExp.prototype[Symbol.matchAll].call(reentrant, "a");
        \\print([...it2].length, inner);
    ,
        \\false
        \\boom
        \\true 1
        \\2 TypeError
        \\
    );
}

test "super(args) and default derived constructor chains run in the interpreter loop" {
    try helpers.expectPrints(
        \\let src = "class C0 { constructor(a) { this.v = a; this.t = new.target.name; } }\n";
        \\for (let i = 1; i <= 1000; i++) src += `class C${i} extends C${i - 1} { constructor(a) { super(a + 1); } }\n`;
        \\const o = new Function(src + "return new C1000(0);")();
        \\print(o.v, o.t);
        \\class Base { constructor(fail) { if (fail) throw new Error("base"); this.t = new.target.name; } }
        \\class Derived extends Base { constructor(fail) { try { super(fail); } catch (e) { return { caught: e.message }; } } }
        \\print(new Derived(false).t, new Derived(true).caught, Reflect.construct(Derived, [false], function F() {}).t);
        \\// Default derived constructors forward through OP_init_ctor.
        \\let defaults = "class D0 { constructor(...a) { this.a = a; } }\n";
        \\for (let i = 1; i <= 1000; i++) defaults += `class D${i} extends D${i - 1} {}\n`;
        \\print(JSON.stringify(new Function(defaults + "return new D1000(1, 2);")().a));
    ,
        \\1000 C1000
        \\Derived base F
        \\[1,2]
        \\
    );
}

test "Proxy.revocable result and a refused stack set through a Proxy" {
    try helpers.expectPrints(
        \\const r = Proxy.revocable({}, {});
        \\print(Object.getPrototypeOf(r) === Object.prototype, String(r));
        \\const setter = Object.getOwnPropertyDescriptor(Error.prototype, "stack").set;
        \\const p = new Proxy({}, { getOwnPropertyDescriptor() { return { get: undefined, set: setter, configurable: true }; }, set() { return false; } });
        \\try { setter.call(p, "x"); } catch (e) { print(e.constructor.name, e.message !== ""); }
    ,
        \\true [object Object]
        \\TypeError true
        \\
    );
}

test "Date toPrimitive accepts only the spec hints" {
    try helpers.expectPrints(
        \\const d = new Date(0);
        \\print(d[Symbol.toPrimitive]("number"), typeof d[Symbol.toPrimitive]("default"));
        \\try { d[Symbol.toPrimitive]("integer"); } catch (e) { print(e.constructor.name); }
    ,
        \\0 string
        \\TypeError
        \\
    );
}

test "JSON.stringify drops omitted object members cleanly" {
    try helpers.expectPrints(
        \\const o = { a: 1, b: undefined, c() {}, d: { e: Symbol(), f: [undefined, () => 0] }, g: 2 };
        \\print(JSON.stringify(o));
        \\print(JSON.stringify(o, null, 2));
        \\print(JSON.stringify(o, (k, v) => (k === "a" || k === "g" ? undefined : v), "-"));
        \\print(JSON.stringify({ x: undefined }, null, 2), JSON.stringify({ x: undefined, y: 1 }, ["x", "y"]));
    ,
        \\{"a":1,"d":{"f":[null,null]},"g":2}
        \\{
        \\  "a": 1,
        \\  "d": {
        \\    "f": [
        \\      null,
        \\      null
        \\    ]
        \\  },
        \\  "g": 2
        \\}
        \\{
        \\-"d": {
        \\--"f": [
        \\---null,
        \\---null
        \\--]
        \\-}
        \\}
        \\{} {"y":1}
        \\
    );
}

test "destructuring a finished generator binds undefined" {
    try helpers.expectPrints(
        \\function* g() { yield 5; return "R"; }
        \\var [a, b] = g();
        \\var [x, y = "dflt"] = g();
        \\var it = g(); it.next(); var [c = "d"] = it;
        \\var e, f; [e, f] = g();
        \\print(a, b, y, c, f);
        \\try { var [[q]] = (function* () { return "r"; })(); } catch (err) { print(err.constructor.name); }
    ,
        \\5 undefined dflt d undefined
        \\TypeError
        \\
    );
}

test "Iterator.zip closes every iterator after one's return throws" {
    try helpers.expectPrints(
        \\const make = (name, ret) => ({ [Symbol.iterator]() { return { next() { return { done: false, value: name }; }, return: ret }; } });
        \\const a = make("a", () => { print("closed a", [1, 2].join("-")); return {}; });
        \\const b = make("b", () => { throw new Error("b"); });
        \\const zipped = Iterator.zip([a, b]);
        \\zipped.next();
        \\try { zipped.return(); } catch (e) { print("caught", e.message); }
    ,
        \\closed a 1-2
        \\caught b
        \\
    );
}

test "direct eval inside with keeps with-object references" {
    try helpers.expectPrints(
        \\var o = { f() { return this === o; }, x: 1 };
        \\with (o) {
        \\  print(eval("f()"), eval("'use strict'; f()"), eval("(function () { return f(); })()"));
        \\}
        \\var x = "g";
        \\with (o) { eval("x = (delete o.x, 2)"); }
        \\print(o.x, x);
    ,
        \\true true true
        \\2 g
        \\
    );
}

test "a global lexical in its TDZ shadows a same-named global data property" {
    try helpers.expectPrints(
        \\globalThis.tdzName = 0;
        \\try { print(eval("tdzName")); } catch (e) { print(e.name, e.message); }
        \\try { print(Function("return tdzName")()); } catch (e) { print(e.name, e.message); }
        \\let tdzName = 1;
        \\print(eval("tdzName"));
    ,
        \\ReferenceError Cannot access 'tdzName' before initialization
        \\ReferenceError Cannot access 'tdzName' before initialization
        \\1
        \\
    );
}

test "stack positions stay correct inside an inlined constructor" {
    try helpers.expectPrints(
        \\function P(x, y) {
        \\  this.x = x;
        \\  this.y = y.z;
        \\}
        \\function make(a, b) {
        \\  var p = new P(a, b);
        \\  return p;
        \\}
        \\for (var i = 0; i < 100; i++) make(i, { z: 1 });
        \\try { make(1, null); } catch (e) {
        \\  print(e.stack.split("\n").slice(0, 2).map((line) => line.replace(/\(.*:(\d+:\d+)\)/, "$1")).join(" | "));
        \\}
        \\// The directive prologue sees any WhiteSpace before its terminator.
        \\try { eval("'use strict'\u3000; undeclaredByDirective = 1"); print("sloppy"); } catch (e) { print(e.name); }
    ,
        \\    at P 3:13 |     at make 6:16
        \\ReferenceError
        \\
    );
}

test "a synthesized class constructor frame points at its class" {
    try helpers.expectPrints(
        \\class A {
        \\  f = null.x;
        \\}
        \\function mk() { return new A(); }
        \\try { mk(); } catch (e) { print(e.stack.split("\n")[1].replace(/\(.*:(\d+:\d+)\)/, "$1")); }
    ,
        \\    at A 1:1
        \\
    );
}

test "Error.captureStackTrace skips frames by function identity" {
    try helpers.expectPrints(
        \\const frames = (stack) => stack.split("\n").filter(Boolean).map((line) => line.trim().split(" ")[1]).join(",");
        \\function inner(o) { Error.captureStackTrace(o); }
        \\function outer() { const o = {}; inner(o); return frames(o.stack); }
        \\print(outer());
        \\const f1 = function dup(o, f) { Error.captureStackTrace(o, f); };
        \\const f2 = function dup() {};
        \\function caller() { const o = {}; f1(o, f2); return JSON.stringify(o.stack); }
        \\print(caller());
        \\function A() { const o = {}; Error.captureStackTrace(o, A); return frames(o.stack); }
        \\function B() { return A(); }
        \\print(B());
    ,
        \\inner,outer,<eval>
        \\""
        \\B,<eval>
        \\
    );
}

test "strict-mode checks after a function body point at their cause" {
    try helpers.expectPrints(
        \\const at = (src) => { try { eval(src); } catch (e) { return e.lineNumber + ":" + e.columnNumber; } };
        \\print(at("function f(a, a) {\n  'use strict';\n}\n\nvar x;"));
        \\print(at("function eval() {\n'use strict';\n}\n\nvar x;"));
        \\print(at("function g(a = 1) {\n  'use strict';\n}\nvar y;"));
    ,
        \\1:15
        \\2:1
        \\2:3
        \\
    );
}

test "RegExp rejects Unicode binary properties ECMA-262 does not list" {
    try helpers.expectPrints(
        \\const r = (source, flags) => { try { new RegExp(source, flags); return "ok"; } catch (e) { return e.name; } };
        \\print(["\\p{IDSU}", "\\p{IDS_Unary_Operator}", "\\P{MCM}", "\\p{Modifier_Combining_Mark}", "\\p{IDSB}"].map((p) => r(p, "u") + "/" + r(p, "v")).join(" "));
    ,
        \\SyntaxError/SyntaxError SyntaxError/SyntaxError SyntaxError/SyntaxError SyntaxError/SyntaxError ok/ok
        \\
    );
}

test "String.prototype[Symbol.iterator] converts any receiver to a string" {
    try helpers.expectPrints(
        \\const it = String.prototype[Symbol.iterator].call([].values());
        \\print(it.next().value, Object.prototype.toString.call(it));
    ,
        \\[ [object String Iterator]
        \\
    );
}

test "RegExp literal search skips leading lookarounds" {
    try helpers.expectPrints(
        \\print(/(?<=\d+)x/.test("1".repeat(50000) + "x"), /(?<=^a*)b/.test("a".repeat(50000) + "b"));
        \\print(/(?<!y)x/.exec("yxax").index, /(?=x)x/.exec("abx").index, /(?<=(\d))x/.exec("a5x")[1], /(?!x)x/.test("xx"));
    ,
        \\true true
        \\3 2 5 false
        \\
    );
}

test "typed array sort, set, construct and error prototypes follow spec order" {
    try helpers.expectPrints(
        \\var ta = new Uint8Array(1 << 20).fill(7); ta[0] = 9; ta.sort(); print(ta[0], ta[ta.length - 1]);
        \\var SavedTypeError = TypeError; globalThis.TypeError = function Fake() {}; var e; try { null.x } catch (err) { e = err }
        \\globalThis.TypeError = SavedTypeError; print(Object.getPrototypeOf(e) === TypeError.prototype, e.name);
        \\var log = []; var t = new Int8Array(4); t.buffer.transfer();
        \\try { t.set([1], { valueOf() { log.push("offset"); return 0 } }); } catch (x) { log.push(x.name) } print(log.join());
        \\var n = 0; Reflect.construct(Int8Array, [new ArrayBuffer(8), { valueOf() { n++; return 0 } }, { valueOf() { n++; return 1 } }]); print(n);
        \\log = []; var nt = new Proxy(function(){}, { get(t, k) { if (k === "prototype") log.push("proto"); return Reflect.get(t, k) } });
        \\Reflect.construct(Uint8Array, [{ get [Symbol.iterator]() { log.push("iter"); return [][Symbol.iterator] }, get length() { log.push("len"); return 0 } }], nt); print(log.join());
    ,
        \\7 9
        \\true TypeError
        \\offset,TypeError
        \\2
        \\proto,iter,len
        \\
    );
}

test "immutable ArrayBuffer is not provided and typed arrays seal through their own define" {
    try helpers.expectPrints(
        \\print(["immutable", "transferToImmutable", "sliceToImmutable"].map(function (k) { return k in ArrayBuffer.prototype; }).join());
        \\for (const f of [Object.seal, Object.freeze]) { try { f(new Uint8Array(2)); } catch (e) { print(e.name); } }
        \\print(Object.isFrozen(Object.freeze(new Uint8Array(0))));
        \\var proto = new Uint8Array(1); var o = Object.create(proto);
        \\print(Reflect.set(proto, 0, 5, 1), Reflect.set(proto, 3, 5, 1), proto[0]);
    ,
        \\false,false,false
        \\TypeError
        \\TypeError
        \\true
        \\false true 0
        \\
    );
}

test "FinalizationRegistry unregister finds cells by token and id" {
    try helpers.expectPrints(
        \\var fr = new FinalizationRegistry(() => {});
        \\var t = {}, t2 = {}, a = {}, b = {}, c = {};
        \\fr.register(a, 1, t); fr.register(b, 2, t);
        \\print(fr.unregister(t), fr.unregister(t));
        \\fr.register(c, 3, t2); print(fr.unregister(t2)); fr.register(c, 4, t2); fr.register(a, 5, t2); print(fr.unregister(t2), fr.unregister(t2));
        \\var tokens = [], targets = [];
        \\for (var i = 0; i < 200; i++) { tokens.push({}); targets.push({}); fr.register(targets[i], i, tokens[i]); }
        \\var ok = 0; for (var i = 199; i >= 0; i -= 2) ok += fr.unregister(tokens[i]);
        \\for (var i = 0; i < 200; i += 2) ok += fr.unregister(tokens[i]);
        \\for (var i = 0; i < 200; i++) ok += fr.unregister(tokens[i]) ? 1000 : 0;
        \\fr.register(a, 6, t); fr.register(b, 7, tokens[5]); print(ok, fr.unregister(tokens[5]), fr.unregister(t), fr.unregister({}));
    ,
        \\true false
        \\true
        \\true false
        \\200 true true false
        \\
    );
}

test "super references, private optional calls, new super and constructor coercion order" {
    try helpers.expectPrints(
        \\class B { get g() { const t = this; return () => t; } }
        \\class C extends B { m() { return [super.g() === this, super["g"]() === this, super.g?.() === this, (super.g)() === this].join(); } }
        \\print(new C().m());
        \\class P { #m() { return this === undefined ? "U" : "ok"; } run() { const o = { c: this }; return [(o?.c.#m)(), (this?.#m)(), (o.c?.#m)()].join(); } }
        \\print(new P().run());
        \\const o = { __proto__: { F: function () { this.q = 1; } }, m() { return new super.F().q + new super["F"]().q; } };
        \\print(o.m());
        \\for (const src of ["new super()", "new super", "new super`t`"]) { try { new Function("return {m(){" + src + "}}"); print("compiled"); } catch (e) { print(e.name); } }
        \\for (const K of [Date, String]) {
        \\  const L = []; const NT = function () {}.bind();
        \\  Object.defineProperty(NT, "prototype", { get() { L.push("proto"); return K.prototype; } });
        \\  Reflect.construct(K, [{ valueOf() { L.push("arg"); return 1; }, toString() { L.push("arg"); return "s"; } }], NT);
        \\  print(L.join());
        \\}
        \\const q = new Set([0]); let n = 0; for (const x of q) { q.delete(x); if (x < 50) q.add(x + 1); n++; } print(n, q.size);
    ,
        \\true,true,true,true
        \\ok,ok,ok
        \\2
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\arg,proto
        \\arg,proto
        \\51 0
        \\
    );
}

test "WeakMap ephemeron chains resolve through object and symbol keys and nested holders" {
    try helpers.expectPrints(
        \\const wm = new WeakMap();
        \\let head;
        \\{
        \\  const keys = []; for (let i = 0; i < 300; i++) keys.push(i % 3 === 1 ? Symbol("s" + i) : { i });
        \\  for (let i = keys.length - 2; i >= 0; i--) wm.set(keys[i], keys[i + 1]);
        \\  // A holder reachable only through an ephemeron value, keyed by the head.
        \\  const inner = new WeakMap(); inner.set(keys[0], { deep: 7 });
        \\  wm.set(keys[keys.length - 1], { end: true, inner });
        \\  head = keys[0];
        \\}
        \\$262.gc(); $262.gc();
        \\let n = 0, cur = head; while (wm.has(cur)) { cur = wm.get(cur); n++; }
        \\print(n, cur.end, cur.inner.get(head).deep);
    ,
        \\300 true 7
        \\
    );
}

test "Iterator.zip padding never reads a done value and Iterator.prototype.constructor is intrinsic" {
    try helpers.expectPrints(
        \\const log = [];
        \\const pad = { [Symbol.iterator]() { return { next() { return { done: true, get value() { log.push("value"); return 1; } }; } }; } };
        \\print(JSON.stringify([...Iterator.zip([[1], [2, 3]], { mode: "longest", padding: pad })]), log.length);
        \\const P = Iterator.prototype, I = Iterator; globalThis.Iterator = 5;
        \\print(P.constructor === I);
        \\globalThis.Iterator = I;
    ,
        \\[[1,2],[null,3]] 0
        \\true
        \\
    );
}

fn expectModuleGraphPrints(modules: []const helpers.MemoryModule, entry_source: []const u8, expected: []const u8) !void {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    var host = helpers.MemoryModules{ .modules = modules };
    var output_buffer: [512]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    _ = try js.evalModuleGraphInMemory(entry_source, &output, "/fixture/main.mjs", &host, std.testing.allocator);
    try std.testing.expectEqualStrings(expected, output.buffered());
}

/// `count` generated modules named `./{prefix}{i}.mjs`; `source` writes
/// module `i`'s body.
fn generatedModules(
    arena: std.mem.Allocator,
    count: usize,
    comptime prefix: []const u8,
    comptime source: fn (std.mem.Allocator, usize, usize) anyerror![]const u8,
) ![]helpers.MemoryModule {
    const modules = try arena.alloc(helpers.MemoryModule, count);
    for (modules, 0..) |*module, i| module.* = .{
        .specifier = try std.fmt.allocPrint(arena, "./" ++ prefix ++ "{d}.mjs", .{i}),
        .path = try std.fmt.allocPrint(arena, "/fixture/" ++ prefix ++ "{d}.mjs", .{i}),
        .source = try source(arena, i, count),
    };
    return modules;
}

test "export star diamonds resolve once per name, not once per path" {
    // Layer i is d{2i} and d{2i+1}, each `export *` from both modules of
    // layer i + 1; the last layer re-exports one leaf, which is reachable
    // along 2^32 paths.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const layers = 32;
    const Source = struct {
        fn body(arena: std.mem.Allocator, i: usize, count: usize) ![]const u8 {
            const leaf = count - 1;
            if (i == leaf) return "export const x = 1; export const y = 2;";
            const next = 2 * (i / 2) + 2;
            if (next == leaf) return std.fmt.allocPrint(arena, "export * from './d{d}.mjs';", .{leaf});
            return std.fmt.allocPrint(arena, "export * from './d{d}.mjs'; export * from './d{d}.mjs';", .{ next, next + 1 });
        }
    };
    const modules = try generatedModules(arena_state.allocator(), 2 * layers + 1, "d", Source.body);
    try expectModuleGraphPrints(modules,
        \\import * as ns from './d0.mjs';
        \\import { x } from './d1.mjs';
        \\print(Object.keys(ns).join(), x);
    , "x,y 1\n");
}

test "export star chains deeper than the native stack resolve" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Source = struct {
        fn body(arena: std.mem.Allocator, i: usize, count: usize) ![]const u8 {
            if (i + 1 == count) return "export const x = 42;";
            return std.fmt.allocPrint(arena, "export * from './s{d}.mjs';", .{i + 1});
        }
        fn run(modules: []const helpers.MemoryModule, result: *anyerror!void) void {
            result.* = expectModuleGraphPrints(modules,
                \\import * as ns from './s0.mjs';
                \\import { x } from './s0.mjs';
                \\print(Object.keys(ns).join(), x);
            , "x 42\n");
        }
    };
    const modules = try generatedModules(arena_state.allocator(), 5_000, "s", Source.body);
    // A 2 MiB thread stack: one native frame per chain link would overflow it.
    var result: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, Source.run, .{ modules, &result });
    thread.join();
    try result;
}

test "module install keeps its resolved request names across a heap-limit collection" {
    const modules = [_]helpers.MemoryModule{
        .{ .specifier = "./dep.mjs", .path = "/fixture/dep.mjs", .source = "export const value = 'dep';" },
        .{ .specifier = "./mid.mjs", .path = "/fixture/mid.mjs", .source = "export { value } from './dep.mjs';" },
    };
    var delta: usize = 0;
    while (delta < 256 * 1024) : (delta += 1024) {
        var js = try helpers.TestEngine.init(std.testing.allocator);
        defer js.deinit();
        var host = helpers.MemoryModules{ .modules = &modules };
        var output_buffer: [256]u8 = undefined;
        var output = std.Io.Writer.fixed(&output_buffer);
        js.runtime.setMemoryLimit(js.runtime.gc.heap_budget.bytes + delta);
        // Over the limit every allocation collects first, so some limit puts
        // a major between interning a resolved request name and publishing
        // the record that traces it. Only success or a clean OOM is allowed.
        _ = js.evalModuleGraphInMemory("import { value } from './mid.mjs'; print(value);", &output, "/fixture/main.mjs", &host, std.testing.allocator) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expectEqualStrings("dep\n", output.buffered());
    }
}

test "assigning to a module namespace export in its TDZ throws TypeError" {
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./m.mjs", .path = "/fixture/m.mjs", .source =
        \\import * as self from './m.mjs';
        \\try { self.later = 2; } catch (e) { print(e.constructor.name); }
        \\print(Reflect.set(self, 'later', 2));
        \\export let later = 1;
        },
    },
        \\import './m.mjs';
    , "TypeError\nfalse\n");
}

test "export star still reports a name two different modules provide as ambiguous" {
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./a.mjs", .path = "/fixture/a.mjs", .source = "export * from './b.mjs'; export * from './c.mjs';" },
        .{ .specifier = "./b.mjs", .path = "/fixture/b.mjs", .source = "export * from './d.mjs'; export const z = 'b';" },
        .{ .specifier = "./c.mjs", .path = "/fixture/c.mjs", .source = "export * from './d.mjs'; export const z = 'c';" },
        .{ .specifier = "./d.mjs", .path = "/fixture/d.mjs", .source = "export const shared = 'd';" },
    },
        \\import * as ns from './a.mjs';
        \\print(Object.keys(ns).join(), ns.shared, 'z' in ns);
    , "shared d false\n");
}

test "module namespace auto-init builds a nested namespace without sharing its shape" {
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./x.mjs", .path = "/fixture/x.mjs", .source = "export let v = 1;" },
        .{ .specifier = "./q.mjs", .path = "/fixture/q.mjs", .source = "export * as a from './x.mjs';" },
        .{ .specifier = "./p.mjs", .path = "/fixture/p.mjs", .source = "export * as a from './q.mjs';" },
    },
        \\import * as P from './p.mjs';
        \\const Q = P.a;
        \\print(Object.keys(Q).join(), Q.a.v, Object.keys(P).join());
    , "a 1 a\n");
}

test "a synchronous cycle member does not wait for its own ancestor's async dependency" {
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./a.mjs", .path = "/fixture/a.mjs", .source = "import './tla.mjs'; import './b.mjs'; print('a');" },
        .{ .specifier = "./b.mjs", .path = "/fixture/b.mjs", .source = "import './a.mjs'; print('b');" },
        .{ .specifier = "./tla.mjs", .path = "/fixture/tla.mjs", .source = "print('tla start'); await 0; print('tla end');" },
    },
        \\import './a.mjs';
    , "tla start\nb\ntla end\na\n");
}

test "an import resolved through a re-export links before the exporter's own turn in a cycle" {
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./a.mjs", .path = "/fixture/a.mjs", .source = "import './b.mjs'; export { x } from './c.mjs';" },
        .{ .specifier = "./b.mjs", .path = "/fixture/b.mjs", .source = "import { x } from './a.mjs'; export const f = () => x;" },
        .{ .specifier = "./c.mjs", .path = "/fixture/c.mjs", .source = "export let x = 'c';" },
    },
        \\import { x } from './a.mjs';
        \\import { f } from './b.mjs';
        \\print(x, f());
    , "c c\n");
}

test "a long static import chain loads, links and evaluates without native recursion" {
    const depth = 2000;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const modules = try arena.alloc(helpers.MemoryModule, depth);
    for (modules, 0..) |*module, index| {
        module.* = .{
            .specifier = try std.fmt.allocPrint(arena, "./m{d}.mjs", .{index}),
            .path = try std.fmt.allocPrint(arena, "/fixture/m{d}.mjs", .{index}),
            .source = if (index + 1 < depth)
                try std.fmt.allocPrint(arena, "import {{ v as w }} from './m{d}.mjs'; export const v = w + 1;", .{index + 1})
            else
                "export const v = 0;",
        };
    }
    try expectModuleGraphPrints(modules,
        \\import { v } from './m0.mjs';
        \\print(v);
    , "1999\n");
}

test "AsyncIteratorClose awaits before the object check and allSettled pairs share AlreadyCalled" {
    try helpers.expectPrints(
        \\const mk = () => ({[Symbol.asyncIterator](){ return {
        \\  next(){ return {value:1,done:false} },
        \\  return(){ return Promise.resolve(5) } } }});
        \\(async()=>{ try { for await (const x of mk()) break; print('break: no error'); } catch(e) { print('break: caught', e.constructor.name); } })();
        \\(async()=>{ try { await (async()=>{ for await (const x of mk()) return 1; })(); print('return: no error'); } catch(e) { print('return: caught', e.constructor.name); } })();
        \\(async()=>{ try { out: for (const o of [1]) { for await (const x of mk()) continue out; } print('continue-label: no error'); } catch(e) { print('continue-label: caught', e.constructor.name); } })();
        \\(async()=>{ const g = (async function*(){ for await (const x of mk()) yield x; })(); await g.next();
        \\  try { await g.return(0); print('gen.return: no error'); } catch(e) { print('gen.return: caught', e.constructor.name); } })();
        \\const C = function (ex) { ex(v => print('resolved ' + JSON.stringify(v)), e => print('rejected ' + e)); };
        \\C.resolve = v => ({ then(r, j) { r(v); j('x'); } });
        \\Promise.allSettled.call(C, [1, 2]);
    ,
        \\resolved [{"status":"fulfilled","value":1},{"status":"fulfilled","value":2}]
        \\break: caught TypeError
        \\continue-label: caught TypeError
        \\return: caught TypeError
        \\gen.return: caught TypeError
        \\
    );
}

test "Map and Set iterators keep their positions while leading tombstones are trimmed" {
    try helpers.expectPrints(
        \\let seed = 7; const rnd = n => { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed % n; };
        \\const out = [];
        \\for (let round = 0; round < 12; round++) {
        \\  const m = rnd(2) ? new Map() : new Set(); const isMap = m instanceof Map;
        \\  const its = [];
        \\  for (let step = 0; step < 400; step++) {
        \\    const op = rnd(10), k = rnd(60);
        \\    if (op < 4) isMap ? m.set(k, step) : m.add(k);
        \\    else if (op < 7) m.delete(k);
        \\    else if (op < 8) its.push(m.keys());
        \\    else if (op < 9 && its.length) { const r = its[rnd(its.length)].next(); out.push(r.done ? 'D' : r.value); }
        \\    else if (rnd(20) === 0) m.clear();
        \\    else { const [first] = m; if (first !== undefined) m.delete(isMap ? first[0] : first); }
        \\  }
        \\  for (const it of its) { let n = 0, s = 0; for (const v of it) { n++; s += v; } out.push(n + ':' + s); }
        \\  out.push('|' + [...m.keys()].join(','));
        \\}
        \\print(out.join(' ').length, out.join(' ').slice(-200));
        \\let h = 0; for (const c of out.join(' ')) h = (h * 31 + c.charCodeAt(0)) | 0; print(h);
        \\const m = new Map(); for (let i = 0; i < 10; i++) m.set(i, i);
        \\const it = m.keys(); it.next();
        \\for (let i = 10; i < 5000; i++) { m.set(i, i); m.delete(i - 10); }
        \\print(m.size, it.next().value);
    ,
        \\859  D D D D D D D D D D D D D D D D D D D D 0:0 |25,12,16,48,56,4,32,52,20,24,0 |44,56,20,40,32 | | | |36,16,0 24 28 12 52 0 8 4 56 48 36 40 20 24 44 52 20 D D D D D D D D D 0:0 |28,4,56,40,44,8,48,24,12
        \\596751151
        \\10 4990
        \\
    );
}

test "re-entrant recursion through generators, bound functions and super() passes 64 levels" {
    try helpers.expectPrints(
        \\function* walk(n) { if (n > 0) yield* walk(n - 1); yield n; }
        \\let count = 0; for (const _ of walk(80)) count++;
        \\const o = { visit(n) { return n ? this.visit(n - 1) + 1 : 0; } }; o.visit = o.visit.bind(o);
        \\let C = class { constructor() { this.depth = 0; } };
        \\for (let i = 0; i < 80; i++) C = class extends C { constructor() { super(); this.depth++; } };
        \\print(count, o.visit(80), new C().depth);
    ,
        \\81 80 80
        \\
    );
}

test "resizable ArrayBuffer resize keeps contents, zero-fills growth and updates views" {
    try helpers.expectPrints(
        \\const ab = new ArrayBuffer(4, { maxByteLength: 1 << 20 }); const all = new Uint8Array(ab); const fixed = new Uint8Array(ab, 1, 2);
        \\all.set([1, 2, 3, 4]); ab.resize(100000); all[99999] = 9; ab.resize(3); ab.resize(8);
        \\print(all.length, [...all].join(), fixed.length, [...fixed].join(), new DataView(ab).getUint8(7));
        \\ab.resize(0); print(all.length, fixed.length); ab.resize(2); print([...all].join());
    ,
        \\8 1,2,3,0,0,0,0,0 2 2,3 0
        \\0 0
        \\0,0
        \\
    );
}

test "captures resolve the innermost binding from every start scope" {
    try helpers.expectPrints(
        \\function outer() {
        \\  let a = 'outer-a', b = 'outer-b'; const fs = [];
        \\  fs.push(() => a);
        \\  { let a = 'inner-a'; fs.push(() => a + b); { let b = 'deep-b'; fs.push(() => a + b); } fs.push(() => b); }
        \\  fs.push(() => a + b);
        \\  function g() { let a = 'g-a'; return () => a + b; }
        \\  fs.push(g());
        \\  let late = 'late';
        \\  fs.push(() => late);
        \\  return fs.map(f => f()).join(' ');
        \\}
        \\print(outer());
    ,
        \\outer-a inner-aouter-b inner-adeep-b outer-b outer-aouter-b g-aouter-b late
        \\
    );
}

test "sloppy script: nested Annex B if-functions, var/let redeclaration, duplicate parameters in eval, arrow var arguments, HTML comments, TDZ through with" {
    try helpers.expectPrints(
        \\function b() {} print(typeof b); { if (true) function b() {} } print(typeof b, "b" in globalThis);
        \\{ { if (true) function nested() {} } } print(typeof nested, "nested" in globalThis);
        \\for (const src of ["(function(b){ { var b; let b; } })", "(function(){ { function a() {} } var a; let a = 1; })", "var z; { let z; }"]) {
        \\  try { (0, eval)(src); print("ok"); } catch (e) { print(e.name); }
        \\}
        \\(function (p, p) { print(p, eval("p")); (function () { print(eval("p")); })(); })(1, 2);
        \\print((() => { var arguments; return typeof arguments; })());
        \\print(eval("'a'\n--> comment\n+1"));
        \\function tdz() { with ({}) { x = 1; } let x; } try { tdz(); } catch (e) { print(e.name); }
    ,
        \\function
        \\function true
        \\function true
        \\SyntaxError
        \\SyntaxError
        \\ok
        \\2 2
        \\2
        \\undefined
        \\a1
        \\ReferenceError
        \\
    );
}

test "iterator helper close keeps the original error; TA species content type; private add on proxies; setFromBase64 stops at a full target; drop skips without value; Iterator.from uses getPrototypeOf" {
    try helpers.expectPrints(
        \\{
        \\function src(retMode) {
        \\  return { next() { return { value: 1, done: false }; }, return() { if (retMode === 'throw') throw new RangeError('from return'); return 5; }, __proto__: Iterator.prototype };
        \\}
        \\function t(n, f) { try { f(); print(n, 'no throw'); } catch (e) { print(n, e.constructor.name + ': ' + e.message); } }
        \\t('map cb throws, return() non-object', () => src('nonobj').map(x => { throw new EvalError('cb'); }).next());
        \\t('filter cb throws, return() non-object', () => src('nonobj').filter(x => { throw new EvalError('cb'); }).next());
        \\t('flatMap cb throws, return() non-object', () => src('nonobj').flatMap(x => { throw new EvalError('cb'); }).next());
        \\t('flatMap returns primitive, return() throws', () => src('throw').flatMap(x => 'ab').next());
        \\t('flatMap returns primitive, return() non-object', () => src('nonobj').flatMap(x => 'ab').next());
        \\}
        \\{
        \\function t(name, f) { try { var r = f(); print(name, 'no throw:', Object.prototype.toString.call(r), String(r)); } catch (e) { print(name, e.constructor.name); } }
        \\function mk() { var a = new Uint8Array([1, 2, 3, 4]); a.constructor = { [Symbol.species]: BigInt64Array }; return a; }
        \\function mkb() { var a = new BigInt64Array([1n, 2n]); a.constructor = { [Symbol.species]: Uint8Array }; return a; }
        \\t('map', () => mk().map(x => true));
        \\t('filter', () => mk().filter(x => false));
        \\t('slice', () => mk().slice(0, 0));
        \\t('subarray', () => mk().subarray(0, 0));
        \\t('bigmap', () => mkb().map(x => 1n));
        \\t('bigslice', () => mkb().slice(0, 0));
        \\t('bigsubarray', () => mkb().subarray(0));
        \\}
        \\{
        \\class B { constructor(o) { return o; } }
        \\class A extends B { #p = 1; static has(o) { return #p in o; } }
        \\var p = new Proxy(Object.preventExtensions({}), { isExtensible(t) { print('isExtensible trap'); return false; } });
        \\try { new A(p); print('no throw; has =', A.has(p)); } catch (e) { print(e.constructor.name); }
        \\}
        \\{
        \\function t(s, len, lch) {
        \\  var u = new Uint8Array(len);
        \\  try { var r = u.setFromBase64(s, { lastChunkHandling: lch }); print(s, len, lch, '=> read', r.read, 'written', r.written, '[' + u + ']'); }
        \\  catch (e) { print(s, len, lch, '=>', e.constructor.name); }
        \\}
        \\t('dea', 1, 'strict');
        \\t('dea', 1, 'loose');
        \\t('AAAAdea', 4, 'strict');
        \\t('AAAAde', 4, 'strict');
        \\t('AAAAd', 4, 'strict');
        \\t('dea=', 1, 'strict');
        \\}
        \\{
        \\var i = 0;
        \\var it = { next() { var k = i++; return { done: false, get value() { print('value read for item', k); return k; } }; }, __proto__: Iterator.prototype };
        \\print('first after drop(2):', it.drop(2).next().value);
        \\}
        \\{
        \\var p = new Proxy({ next() { return { value: 1, done: true }; } }, { getPrototypeOf(t) { print('getPrototypeOf trap'); return Iterator.prototype; } });
        \\print(Iterator.from(p) === p);
        \\}
    ,
        \\map cb throws, return() non-object EvalError: cb
        \\filter cb throws, return() non-object EvalError: cb
        \\flatMap cb throws, return() non-object EvalError: cb
        \\flatMap returns primitive, return() throws TypeError: value is not iterable
        \\flatMap returns primitive, return() non-object TypeError: value is not iterable
        \\map TypeError
        \\filter TypeError
        \\slice TypeError
        \\subarray TypeError
        \\bigmap TypeError
        \\bigslice TypeError
        \\bigsubarray TypeError
        \\isExtensible trap
        \\TypeError
        \\dea 1 strict => read 0 written 0 [0]
        \\dea 1 loose => read 0 written 0 [0]
        \\AAAAdea 4 strict => read 4 written 3 [0,0,0,0]
        \\AAAAde 4 strict => SyntaxError
        \\AAAAd 4 strict => SyntaxError
        \\dea= 1 strict => read 0 written 0 [0]
        \\value read for item 2
        \\first after drop(2): 2
        \\getPrototypeOf trap
        \\true
        \\
    );
}

test "module evaluation follows the spec cycle, error and async-parent rules" {
    // scc_error
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./a.mjs", .path = "/fixture/a.mjs", .source =
        \\import './b.mjs';
        \\throw new Error('A');
        },
        .{ .specifier = "./b.mjs", .path = "/fixture/b.mjs", .source =
        \\import './a.mjs';
        \\print('b ran');
        },
    },
        \\globalThis.print ??= (...a) => console.log(...a);
        \\let first;
        \\try { await import('./a.mjs'); print('a ok'); } catch (e) { first = e; print('a err', e.message); }
        \\try { await import('./b.mjs'); print('b ok'); } catch (e) { print('b err', e.message, e === first); }
    , "b ran\na err A\nb err A true\n");
    // first_rejection_wins
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./fast.mjs", .path = "/fixture/fast.mjs", .source =
        \\await 0; print('fast throws'); throw new Error('FAST');
        },
        .{ .specifier = "./parent.mjs", .path = "/fixture/parent.mjs", .source =
        \\import './slow.mjs'; import './fast.mjs'; print('parent ran');
        },
        .{ .specifier = "./slow.mjs", .path = "/fixture/slow.mjs", .source =
        \\for (let i = 0; i < 20; i++) await 0; print('slow throws'); throw new Error('SLOW');
        },
    },
        \\globalThis.print ??= (...a) => console.log(...a);
        \\import('./parent.mjs').then(() => print('ok'), e => print('rejected with', e.message));
    , "fast throws\nrejected with FAST\nslow throws\n");
    // errored_dep_order
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./bad.mjs", .path = "/fixture/bad.mjs", .source =
        \\throw new Error('BAD');
        },
        .{ .specifier = "./m.mjs", .path = "/fixture/m.mjs", .source =
        \\import './bad.mjs';
        \\import './other.mjs';
        \\print('m ran');
        },
        .{ .specifier = "./other.mjs", .path = "/fixture/other.mjs", .source =
        \\print('other ran');
        \\throw new Error('OTHER');
        },
    },
        \\globalThis.print ??= (...a) => console.log(...a);
        \\try { await import('./bad.mjs'); } catch (e) { print('first', e.message); }
        \\try { await import('./m.mjs'); print('m ok'); } catch (e) { print('m err', e.message); }
    , "first BAD\nm err BAD\n");
    // reimport_runs_siblings
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./a.mjs", .path = "/fixture/a.mjs", .source =
        \\import './thrower.mjs';
        \\import './later.mjs';
        \\print('a ran');
        },
        .{ .specifier = "./later.mjs", .path = "/fixture/later.mjs", .source =
        \\print('later ran');
        },
        .{ .specifier = "./thrower.mjs", .path = "/fixture/thrower.mjs", .source =
        \\throw new Error('T');
        },
    },
        \\globalThis.print ??= (...a) => console.log(...a);
        \\try { await import('./a.mjs'); print('ok'); } catch (e) { print('err', e.message); }
        \\try { await import('./a.mjs'); print('ok'); } catch (e) { print('err2', e.message); }
    , "err T\nerr2 T\n");
    // scc_member_early_resolve
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./a.mjs", .path = "/fixture/a.mjs", .source =
        \\import './b.mjs';
        \\import './c.mjs';
        \\print('a ran');
        },
        .{ .specifier = "./b.mjs", .path = "/fixture/b.mjs", .source =
        \\import './a.mjs';
        \\print('b ran');
        },
        .{ .specifier = "./c.mjs", .path = "/fixture/c.mjs", .source =
        \\print('c start');
        \\for (let i = 0; i < 5; i++) await 0;
        \\print('c end');
        },
    },
        \\globalThis.print ??= (...a) => console.log(...a);
        \\import('./a.mjs').then(() => print('a resolved'));
        \\import('./b.mjs').then(() => print('b resolved'));
    , "b ran\nc start\nc end\na ran\na resolved\nb resolved\n");
    // hang_reject
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./m0.mjs", .path = "/fixture/m0.mjs", .source =
        \\import { x2 } from './m2.mjs';
        \\export let x0 = 0;
        },
        .{ .specifier = "./m1.mjs", .path = "/fixture/m1.mjs", .source =
        \\await Promise.reject(new Error('MR1'));
        },
        .{ .specifier = "./m2.mjs", .path = "/fixture/m2.mjs", .source =
        \\export { x0 as rx0_2 } from './m0.mjs';
        \\export * from './m1.mjs';
        \\export let x2 = 2;
        },
    },
        \\globalThis.print ??= (...a) => console.log(...a);
        \\try { await import('./m0.mjs'); print('ok'); } catch (e) { print('err', e.message); }
    , "err MR1\n");
    // An async dependency's completion reaches its synchronous parent in a
    // later reaction, after microtasks queued earlier.
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./dep.mjs", .path = "/fixture/dep.mjs", .source = "print('dep start'); await 0; print('dep end'); Promise.resolve().then(() => print('dep microtask 1')).then(() => print('dep microtask 2'));" },
        .{ .specifier = "./parent.mjs", .path = "/fixture/parent.mjs", .source = "import './dep.mjs'; print('parent runs');" },
    },
        \\import './parent.mjs'; print('main runs');
    , "dep start\ndep end\ndep microtask 1\nparent runs\nmain runs\ndep microtask 2\n");
    // Await resolves a thenable once: its `then` is read by PromiseResolve,
    // not again when the module resumes.
    try expectModuleGraphPrints(&.{},
        \\let n = 0;
        \\const obj = { get then() { n++; return n === 1 ? undefined : (res) => { print('hijacked'); res('other'); }; } };
        \\const v = await Promise.resolve(obj);
        \\print(v === obj ? 'resumed with obj' : 'resumed with ' + v, n);
    , "resumed with obj 1\n");
    // An async module's completion is handled on its internal capability,
    // not through PromiseResolve: only `then` and the await read `constructor`.
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./dep.mjs", .path = "/fixture/dep.mjs", .source = "await null; throw new Error('boom');" },
    },
        \\let n = 0;
        \\const orig = Promise;
        \\Object.defineProperty(Promise.prototype, 'constructor', { get() { n++; return orig; }, configurable: true });
        \\await import('./dep.mjs').then(() => print('ok'), e => print('rej', e.message, n));
    , "rej boom 2\n");
    // hang_cycle_async
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./a.mjs", .path = "/fixture/a.mjs", .source = "import './tla.mjs'; import './b.mjs'; print('a');" },
        .{ .specifier = "./b.mjs", .path = "/fixture/b.mjs", .source = "import './a.mjs'; print('b');" },
        .{ .specifier = "./tla.mjs", .path = "/fixture/tla.mjs", .source = "print('tla start'); await 0; print('tla end');" },
    },
        \\import './a.mjs';
    , "tla start\nb\ntla end\na\n");
}

test "import() waiting on a context-evaluated TLA module settles when it finishes" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const dir = helpers.scratchDirForProcess(".zig-cache/context-eval-self-import");
    var dir_fulfilled_mjs_buf: [512]u8 = undefined;
    const dir_fulfilled_mjs = try std.fmt.bufPrint(&dir_fulfilled_mjs_buf, "{s}/fulfilled.mjs", .{dir});
    var dir_rejected_mjs_buf: [512]u8 = undefined;
    const dir_rejected_mjs = try std.fmt.bufPrint(&dir_rejected_mjs_buf, "{s}/rejected.mjs", .{dir});
    std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
    var state = engine.exec.module_graph.DynamicImportState{
        .runtime = js.runtime,
        .output = null,
        .env = .{ .io = std.testing.io, .allocator = std.testing.allocator, .max_source_size = 4096 },
    };
    defer state.deinit();
    var loader_scope = try engine.exec.module_graph.installDynamicImport(&state);
    defer loader_scope.deinit();

    // The import job runs while the body is parked at an await, so it finds
    // the record mid-evaluation and waits on it.
    _ = try js.evalWithOptions(
        \\globalThis.fulfilled = "pending";
        \\import("./fulfilled.mjs").then(ns => { globalThis.fulfilled = "ok " + ns.v; });
        \\await 0; await 0;
        \\export const v = 7;
    , .{ .mode = .module, .filename = dir_fulfilled_mjs });
    try std.testing.expectError(error.JSException, js.evalWithOptions(
        \\globalThis.rejected = "pending";
        \\import("./rejected.mjs").catch(e => { globalThis.rejected = "caught " + e.message; });
        \\await 0; await 0;
        \\throw new Error("boom");
    , .{ .mode = .module, .filename = dir_rejected_mjs }));
    _ = js.context.takeException();
    try state.runJobs(js.context);
    try std.testing.expectEqual(@as(usize, 0), state.waiters.items.len);
    _ = try js.eval(
        \\assert.sameValue(globalThis.fulfilled, "ok 7");
        \\assert.sameValue(globalThis.rejected, "caught boom");
    );
}

test "top-level for await marks the module async and reads value only while not done" {
    try expectModuleGraphPrints(&.{},
        \\let n = 0;
        \\const it = { [Symbol.asyncIterator]() { return this; }, next() {
        \\  return Promise.resolve({ get done() { print("done-get"); return ++n > 1; },
        \\    get value() { print("value-get"); return n; } }); } };
        \\for await (const v of it) print("v", v);
        \\print("end");
    ,
        \\done-get
        \\value-get
        \\v 1
        \\done-get
        \\end
        \\
    );
}

test "RegExp class \\k with named groups, JS empty classes and lookbehind surrogate quantifiers" {
    try helpers.expectPrints(
        \\var r = [];
        \\["(?<a>x)[\\k]", "[\\k](?<a>x)", "(?<a>x)[\\k<a>]"].forEach(function (p) {
        \\  try { new RegExp(p); r.push("ok"); } catch (e) { r.push(e.name); }
        \\});
        \\r.push(new RegExp("[\\k]").test("k"));
        \\r.push(/a[]|b/.test("b"), /(a)[](b)|(c)/.exec("c")[3]);
        \\r.push(JSON.stringify(/(?<=😀+)x/.exec("\uD83D\uDE00\uDE00x")));
        \\r.push(JSON.stringify(/(?<=a😀*)x/.exec("a\uD83Dx")));
        \\r.push(/(?<=😀{2})x/.test("\uD83D\uDE00\uDE00x"));
        \\print(r.join(" "));
    , "SyntaxError SyntaxError SyntaxError true true c [\"x\"] [\"x\"] true\n");
}

test "%TypedArray% throws before reading newTarget.prototype" {
    try helpers.expectPrints(
        \\var TA = Object.getPrototypeOf(Int8Array), log = [];
        \\var nt = new Proxy(function () {}, { get: function (t, k) { log.push(String(k)); return t[k]; } });
        \\try { Reflect.construct(TA, [], nt); } catch (e) { log.push(e.name); }
        \\class X extends TA { constructor() { super(); } }
        \\try { new X(); } catch (e) { log.push(e.name); }
        \\class A extends Int8Array {}
        \\var a = new A(3);
        \\log.push(a.length, a instanceof A);
        \\print(log.join(","));
    , "TypeError,TypeError,3,true\n");
}

test "private in finds setter-only accessors; bare super and shorthand arguments in class initializers are early errors" {
    try helpers.expectPrints(
        \\class C {
        \\  set #s(v) {}
        \\  static set #ss(v) {}
        \\  static a(o) { return #s in o; }
        \\  static b(o) { return #ss in o; }
        \\  static c(o) { return eval('#s in o'); }
        \\}
        \\var r = [C.a(new C), C.a({}), C.b(C), C.b(new C), C.c(new C)];
        \\["class C extends Object { m() { return (super).x } }",
        \\ "class C extends Object { constructor() { (super)() } }",
        \\ "({ m() { return super?.x } })",
        \\ "class C { x = { arguments } }",
        \\ "class C { static { ({ arguments }) } }",
        \\ "class C { x = function () { return { arguments } } }",
        \\ "({ m() { return super.x + super['y'] } })"].forEach(function (src) {
        \\  try { new Function(src); r.push("ok"); } catch (e) { r.push(e.name); }
        \\});
        \\print(r.join(" "));
    , "true false true false true SyntaxError SyntaxError SyntaxError SyntaxError SyntaxError ok ok\n");
}

test "Promise.allSettled result records inherit from Object.prototype" {
    try expectModuleGraphPrints(&.{},
        \\const v = await Promise.allSettled([1, Promise.reject(2)]);
        \\print(Object.getPrototypeOf(v[0]) === Object.prototype, Object.getPrototypeOf(v[1]) === Object.prototype, String(v[0]), v[1].reason);
    ,
        \\true true [object Object] 2
        \\
    );
}

test "__defineGetter__ and __defineSetter__ use the typed array [[DefineOwnProperty]]" {
    try helpers.expectPrints(
        \\var t = new Uint8Array(3), r = [];
        \\[["0", true], ["5", false], ["-0", false], [1.5, false]].forEach(function (c) {
        \\  try { t[c[1] ? "__defineSetter__" : "__defineGetter__"](c[0], function () {}); r.push("ok"); } catch (e) { r.push(e.name); }
        \\});
        \\var o = {}; o.__defineGetter__("g", function () { return 7; });
        \\r.push(t[0], o.g);
        \\print(r.join(" "));
    , "TypeError TypeError TypeError TypeError 0 7\n");
}

test "join and JSON.stringify of a huge sparse array fail fast at the string length limit" {
    try helpers.expectPrints(
        \\var a = []; a[4294967294] = 1;
        \\var r = [];
        \\try { a.join(); } catch (e) { r.push(e.name); }
        \\try { JSON.stringify(a); } catch (e) { r.push(e.name); }
        \\r.push([1, , 3].join("-"), JSON.stringify([1, , 3]));
        \\print(r.join(" "));
    , "InternalError InternalError 1--3 [1,null,3]\n");
}

test "short forward jumps account for lowered-direct carrier growth" {
    // Each computed key lowers to a one-byte to_propkey that the final writer
    // expands to carrier + tag; around 21 of them used to push an estimated
    // 8-bit forward jump out of range ("internal compiler error").
    try helpers.expectPrints(
        \\var r = [];
        \\for (var n = 14; n <= 32; n++) {
        \\  var body = "var o = {" + Array(n).fill("[null]: null").join(", ") + "};";
        \\  try {
        \\    var f = new Function("c", "if (c) { " + body + " } return 1;");
        \\    var g = new Function("c", "var r; if (c) { " + body + " r = 1; } else { r = 2; } return r;");
        \\    r.push(f(0) + f(1) + g(0) + g(1));
        \\  } catch (e) { r.push(e.name); }
        \\}
        \\print(r.join(" "));
    , "5 5 5 5 5 5 5 5 5 5 5 5 5 5 5 5 5 5 5\n");
}

test "runtime errors without a local handler carry the throwing function's frame" {
    try helpers.expectPrints(
        \\function b() { var z = Symbol(); return z + 1; }
        \\function c() { var z = 1n; return z * 1; }
        \\function outer() { return b(); }
        \\var r = [];
        \\for (var fn of [b, c, outer]) {
        \\  try { fn(); } catch (e) { r.push(e.name + ":" + /at (\w+)/.exec(e.stack)[1]); }
        \\}
        \\try { outer(); } catch (e) { r.push(e.stack.includes("at outer")); }
        \\print(r.join(" "));
    , "TypeError:b TypeError:c TypeError:b true\n");
}

test "iterator helper return before start completes first; zip results have no own methods; iterator TypeErrors carry messages" {
    try helpers.expectPrints(
        \\var log = [];
        \\var base = { __proto__: Iterator.prototype, next: function () { return { done: false }; },
        \\  return: function () { log.push(JSON.stringify(h.next()), JSON.stringify(h.return())); return {}; } };
        \\var h = base.map(function (x) { return x; });
        \\log.push(JSON.stringify(h.return()));
        \\log.push(JSON.stringify(Reflect.ownKeys(Iterator.zip([[1]]))));
        \\var m = function (f) { try { f(); } catch (e) { return e.name + ":" + e.message; } };
        \\log.push(m(function () { for (var x of { [Symbol.iterator]: function () { return { next: function () { return 3; } }; } }); }));
        \\log.push(m(function () { Object.getPrototypeOf([].values()).next.call({}); }));
        \\print(log.join(" | "));
    , "{\"done\":true} | {\"done\":true} | {\"done\":true} | [] | TypeError:iterator must return an object | TypeError:method called on incompatible receiver\n");
}

test "an interrupt raised inside an iterator's return() during a throw is not swallowed" {
    if (core.gc.forensics.stressing()) return error.SkipZigTest;
    const cases = [_][]const u8{
        // for-of body throw → IteratorClose from the unwinder
        \\for (const x of spinningReturn()) throw new Error("body");
        ,
        // array destructuring whose element initializer throws
        \\const [a = (() => { throw new Error("init"); })()] = spinningReturn();
        ,
        // iterator helper whose callback throws
        \\spinningReturn().map(() => { throw new Error("callback"); }).next();
        ,
        // Iterator.prototype.some whose predicate throws
        \\spinningReturn().some(() => { throw new Error("predicate"); });
        ,
        // Object.fromEntries with a non-object entry (native close-for-throw)
        \\Object.fromEntries(spinningReturn());
        ,
        // Array.from whose mapper throws
        \\Array.from(spinningReturn(), () => { throw new Error("mapper"); });
        ,
        // Math.sumPrecise over a non-number
        \\Math.sumPrecise(spinningReturn());
    };
    inline for (cases) |body| {
        var js = try helpers.TestEngine.init(std.testing.allocator);
        defer js.deinit();
        _ = try js.eval(
            \\globalThis.caught = "none";
            \\globalThis.spinningReturn = function () {
            \\  return { __proto__: Iterator.prototype, next() { return { done: false, value: 1 }; },
            \\    return() { for (;;) {} } };
            \\};
            \\globalThis.run = function () {
            \\  try {
        ++ body ++
            \\
            \\  } catch (e) { caught = "caught " + e.message; }
            \\  return "finished";
            \\};
        );
        const global = try engine.exec.zjs_vm.contextGlobal(js.context);
        const run = try global.getProperty(try js.runtime.internAtom("run"));
        var state = InterruptTestState{ .stop = true };
        js.runtime.setInterruptHandler(InterruptTestState.poll, &state);
        defer js.runtime.setInterruptHandler(null, null);
        try std.testing.expectError(error.Interrupted, engine.exec.call_runtime.callValueOrBytecodeRoot(js.context, global, core.JSValue.undefinedValue(), run, &.{}));
        try std.testing.expect(js.context.exceptionIsUncatchable());
        _ = js.context.takeException();
        js.runtime.setInterruptHandler(null, null);
        const caught = try global.getProperty(try js.runtime.internAtom("caught"));
        var buffer = zjs.ByteList.empty;
        defer buffer.deinit(js.runtime.nativeAllocator());
        try engine.exec.value_ops.appendRawString(js.runtime, &buffer, caught);
        try std.testing.expectEqualStrings("none", buffer.items);
    }
}

test "long-needle indexOf and lastIndexOf match a naive search and stay linear" {
    // Under ZJS_GC_STRESS thirty random cases still cover the search shapes (28 s at full size).
    try helpers.expectPrintsStressScaled(false,
        \\var seed = 7; function rnd(n) { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed % n; }
        \\function naiveIdx(h, n, from) { for (var i = Math.max(0, from); i + n.length <= h.length; i++) if (h.substr(i, n.length) === n) return i; return -1; }
        \\function naiveLast(h, n, from) { for (var i = Math.min(from, h.length - n.length); i >= 0; i--) if (h.substr(i, n.length) === n) return i; return -1; }
        \\var alpha = ["ab", "aab", "aĀ"], bad = 0;
        \\for (var t = 0; t < 300; t++) {
        \\  var a = alpha[rnd(alpha.length)];
        \\  var mk = function (len) { var s = ""; for (var i = 0; i < len; i++) s += a[rnd(a.length)]; return s; };
        \\  var m = 64 + rnd(40), n = mk(m);
        \\  if (rnd(3) === 0) { var p = mk(1 + rnd(4)); n = p.repeat(Math.ceil(m / p.length)).slice(0, m); }
        \\  var h = mk(m + rnd(300));
        \\  if (rnd(2) === 0) { var at = rnd(h.length - m + 1); h = h.slice(0, at) + n + h.slice(at + m); }
        \\  var from = rnd(h.length + 10) - 5;
        \\  if (h.indexOf(n, from) !== naiveIdx(h, n, from) || h.lastIndexOf(n) !== naiveLast(h, n, h.length)) bad++;
        \\}
        \\var hay = "a".repeat(200000), needle = "a".repeat(20000) + "b";
        \\print(bad, hay.indexOf(needle), hay.lastIndexOf(needle), hay.includes(needle), (hay + needle).indexOf(needle));
    , "0 -1 -1 false 200000\n", &.{.{ "for (var t = 0; t < 300; t++)", "for (var t = 0; t < 30; t++)" }}, &.{});
}

test "RegExp.lastParen is the last group even when it did not participate; NFC keeps U+11A7 after an LV syllable" {
    try helpers.expectPrints(
        \\var r = [];
        \\/(x)(y)?/.exec("zxz"); r.push(JSON.stringify(RegExp.lastParen));
        \\/(x)(y)?/.exec("zxyz"); r.push(RegExp.lastParen);
        \\/(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)/.exec("abcdefghijk"); r.push(RegExp["$+"], RegExp.$9);
        \\var cps = function (s) { return Array.from(s, function (c) { return c.codePointAt(0).toString(16); }).join("+"); };
        \\r.push(cps("\uAC00\u11A7x".normalize("NFC")), cps("\uAC00\u11A8".normalize("NFC")));
        \\print(r.join(" "));
    , "\"\" y k i ac00+11a7+78 ac01\n");
}

test "TypedArray species defaults use the realm intrinsic, not the global binding; shift on a String wrapper names its error" {
    try helpers.expectPrints(
        \\var U = Uint8Array, ta = new U(2), r = [];
        \\globalThis.Uint8Array = function () { throw new Error("hijacked"); };
        \\[function () { return ta.toReversed(); }, function () { return ta.with(0, 1); }, function () { return ta.toSorted(); }, function () { return ta.slice(); }].forEach(function (f) {
        \\  try { r.push(Object.getPrototypeOf(f()) === U.prototype); } catch (e) { r.push(e.message); }
        \\});
        \\delete globalThis.Uint8Array;
        \\r.push(Object.getPrototypeOf(ta.map(function (x) { return x; })) === U.prototype);
        \\try { Array.prototype.shift.call("ab"); } catch (e) { r.push(e.name + ":" + e.message); }
        \\print(r.join(" "));
    , "true true true true true TypeError:property is read-only\n");
}

test "setFromBase64 follows FromBase64: read counts trailing whitespace, '=' is validated at once, result is ordinary; set orders +Infinity after bounds" {
    try helpers.expectPrints(
        \\var r = [];
        \\["Zg==\n", "Zm9v  ", "   "].forEach(function (s) { r.push(new Uint8Array(8).setFromBase64(s).read); });
        \\["ab=c", "=ab"].forEach(function (s) { try { new Uint8Array(2).setFromBase64(s); r.push("ok"); } catch (e) { r.push(e.name); } });
        \\var res = new Uint8Array(1).setFromHex("ff");
        \\r.push(Object.getPrototypeOf(res) === Object.prototype, Object.getPrototypeOf(new Uint8Array(1).setFromBase64("Zg==")) === Object.prototype);
        \\var ta = new Uint8Array(new ArrayBuffer(4, { maxByteLength: 8 }), 2, 2); ta.buffer.resize(1);
        \\try { ta.set([1], Infinity); } catch (e) { r.push(e.name); }
        \\var log = [];
        \\try { new Uint8Array(4).set({ get length() { log.push("len"); return 0; } }, Infinity); } catch (e) { log.push(e.name); }
        \\r.push(log.join("+"));
        \\print(r.join(" "));
    , "5 6 3 SyntaxError SyntaxError true true TypeError len+RangeError\n");
}

test "private strict arguments length observes actual arity through calls and construction" {
    try helpers.expectPrints(
        \\function count(a,b) { 'use strict'; return a ? arguments.length : arguments.length+10; }
        \\class Parent { constructor(n) { this.n=n; } }
        \\class Child extends Parent { constructor(x,y) { super(arguments.length); } }
        \\function alias(){'use strict'; const a=arguments; a.length=9; return arguments.length}
        \\function closure(){'use strict'; const f=()=>arguments; delete f().length; return arguments.length}
        \\function dynamic(){'use strict'; eval('arguments.length = 11'); return arguments.length}
        \\function merged(x){'use strict'; return (x ? {length:17} : arguments).length}
        \\function both(x){'use strict'; return arguments.length + x.length + arguments.length}
        \\print([count(), count(1), count(1,undefined), count.apply(null,[1,2,3]),
        \\       count.bind(null,1)(2), new Child().n, new Child(1,2,3).n,
        \\       alias(1), typeof closure(2), dynamic(3), merged(1), merged(0,0), both('abc',1)].join(' '));
    , "10 1 2 3 2 0 3 9 undefined 11 17 2 7\n");
}

test "a bound function's combined argument list obeys the argument cap" {
    try helpers.expectPrints(
        \\function F() { return arguments.length; }
        \\var B = F.bind(null, ...Array(40000).fill(1)), r = [];
        \\try { B(...Array(40000).fill(2)); r.push("ok"); } catch (e) { r.push(e.name); }
        \\try { new (function () {}.bind(null, ...Array(40000)))(...Array(40000)); r.push("ok"); } catch (e) { r.push(e.name); }
        \\r.push(B(...Array(20000).fill(2)));
        \\print(r.join(" "));
    , "RangeError RangeError 60000\n");
}

test "for await exited by a throw awaits the iterator's return() before rethrowing" {
    try expectModuleGraphPrints(&.{},
        \\const log = [];
        \\const it = { [Symbol.asyncIterator]() { return this; },
        \\  next() { return Promise.resolve({ done: false, value: 1 }); },
        \\  return() { log.push("return"); return { then(r) { log.push("return-then"); r({}); } }; } };
        \\const throwsReturn = { [Symbol.asyncIterator]() { return this; },
        \\  next() { return Promise.resolve({ done: false, value: 1 }); },
        \\  return() { throw new Error("close"); } };
        \\Promise.resolve().then(() => log.push("t1")).then(() => log.push("t2"));
        \\try { for await (const x of it) throw new RangeError("body"); } catch (e) { log.push("caught " + e.name); }
        \\try { for await (const [a] of it) {} } catch (e) { log.push("destructure " + e.name); }
        \\try { for await (const x of throwsReturn) throw new Error("orig"); } catch (e) { log.push("kept " + e.message); }
        \\print(log.join(","));
    ,
        \\t1,return,t2,return-then,caught RangeError,return,return-then,destructure TypeError,kept orig
        \\
    );
}

test "await using awaits each resource in the function and aggregates errors" {
    try expectModuleGraphPrints(&.{},
        \\const log = [];
        \\const errStr = (e) => e instanceof SuppressedError ? "Supp(" + errStr(e.error) + "," + errStr(e.suppressed) + ")" : e.message;
        \\const A = (n, how) => ({ [Symbol.asyncDispose]() { log.push("dispose " + n);
        \\  if (how == "throw") throw new Error("A" + n); if (how == "reject") return Promise.reject(new Error("R" + n)); } });
        \\Promise.resolve().then(() => log.push("t1")).then(() => log.push("t2"));
        \\{ await using a = A(1); log.push("body"); }
        \\log.push("after");
        \\{ await using n = null; }
        \\log.push("after-null");
        \\try { { await using a = A(1, "reject"), b = A(2, "throw"); } } catch (e) { log.push(errStr(e)); }
        \\try { { await using a = A(1, "reject"), b = A(2, "reject"); throw new Error("body"); } } catch (e) { log.push(errStr(e)); }
        \\// A sync resource left after the awaited one still runs on the async path.
        \\async function mixed() { using x = { [Symbol.dispose]() { log.push("x"); throw new Error("X"); } }; await using y = A(3, "throw"); }
        \\await mixed().catch((e) => log.push(errStr(e)));
        \\print(log.join(","));
    ,
        \\body,dispose 1,t1,after,t2,after-null,dispose 2,dispose 1,Supp(R1,A2),dispose 2,dispose 1,Supp(R1,Supp(R2,body)),dispose 3,x,Supp(X,A3)
        \\
    );
}

test "tagged template objects inherit the Array.prototype of the realm that evaluates them" {
    try helpers.expectPrints(
        \\const other = $262.createRealm().global;
        \\const local = ((s) => s)`a${1}b`;
        \\const foreign = other.eval("((s) => s)`a${1}b`");
        \\const viaFunction = other.Function("return ((s) => s)`x`")();
        \\print(Object.getPrototypeOf(local) === Array.prototype,
        \\  Object.getPrototypeOf(foreign) === other.Array.prototype,
        \\  Object.getPrototypeOf(foreign.raw) === other.Array.prototype,
        \\  Object.getPrototypeOf(viaFunction) === other.Array.prototype);
    ,
        \\true true true true
        \\
    );
}

test "array-pattern elisions step the iterator without reading the result's value" {
    try helpers.expectPrints(
        \\var out = [];
        \\function mk(steps, tag) {
        \\  var i = 0;
        \\  return { [Symbol.iterator]() { return {
        \\    next() { var s = steps[i++]; if (s === "throw") throw new Error("next"); if (s === "prim") return 1;
        \\      return { done: s === "end", get value() { out.push(tag + i); return i; } }; },
        \\    return() { out.push(tag + ":return"); return {}; } }; } };
        \\}
        \\function t(f) { try { f(); } catch (e) { out.push(e.constructor.name); } }
        \\var a, b;
        \\t(() => { [a, , b] = mk(["v", "v", "v", "v"], "A"); });
        \\t(() => { [a, , b] = mk(["v", "throw"], "T"); });
        \\t(() => { [a, , b] = mk(["v", "prim"], "P"); });
        \\t(() => { [a, , , , b] = mk(["v", "end"], "E"); out.push(String(b)); });
        \\t(() => { let [x, , y] = mk(["v", "v", "v", "v"], "L"); });
        \\t(() => { (function ([x, , y]) {})(mk(["v", "v", "v", "v"], "F")); });
        \\t(() => { [, ] = mk(["v"], "S"); });
        \\print(out.join());
    ,
        \\A1,A3,A:return,T1,Error,P1,TypeError,E1,undefined,L1,L3,L:return,F1,F3,F:return,S:return
        \\
    );
}

test "a call expression as a sloppy for-in/of target is evaluated per iteration" {
    try helpers.expectPrints(
        \\var log = [];
        \\globalThis.log = log;
        \\globalThis.f = function () { log.push("f"); return {}; };
        \\globalThis.xs = function (n) { log.push("iterable"); return Array(n).fill(0); };
        \\globalThis.it = function () { return { [Symbol.iterator]() { return {
        \\  next() { log.push("next"); return { done: false, value: 1 }; },
        \\  return() { log.push("return"); return {}; } }; } }; };
        \\function t(src) { try { (0, eval)(src); } catch (e) { log.push(e.constructor.name); } }
        \\t("for (f() of xs(0));");
        \\t("for (f() in {});");
        \\t("for (f() of it());");
        \\t("for (f() in {a: 1});");
        \\print(log.join());
    ,
        \\iterable,next,f,return,ReferenceError,f,ReferenceError
        \\
    );
}

test "TypeScript enum and namespace of one name keep separate members; get<T>/set<T> methods; namespace exports infer no name" {
    try helpers.expectPrints(
        \\const A = "outer"; enum E { A }
        \\namespace E { export function fn() { return A; } }
        \\const k = 1; namespace F { export const k = 10; }
        \\enum F { V = k + 0 }
        \\enum G { X } enum G { Y = X + 1 }
        \\namespace M { export const x = 1; } namespace M { export const y = x + 1; }
        \\print(E.fn(), F.V, G.Y, M.y);
        \\const o = { get<T>() { return 1; }, set<T>(v: T) { return 2; } };
        \\print(o.get(), o.set(0));
        \\namespace N { const a = () => {}; export const fe = function () {}; export let ce = class {}; export var ar = () => {};
        \\  export const { d = () => {} } = {} as any; export const g = a; export function f() {} }
        \\print(JSON.stringify([N.fe.name, N.ce.name, N.ar.name, N.d.name, N.g.name, N.f.name]));
    ,
        \\outer 1 1 2
        \\1 2
        \\["","","","","a","f"]
        \\
    );
}

test "Date.parse reads a signed number after the year as a UTC offset, never a second year" {
    try helpers.expectPrints(
        \\const p = (s) => { const t = Date.parse(s); return Number.isNaN(t) ? "NaN" : new Date(t).toISOString(); };
        \\print(p("Jan 1 2020 GMT-0500"), p("Jan 1 2020 UTC+5"), p("Wed Jan 01 2020 GMT+0000"));
        \\print(p("Jan 1 2020 +1x"), p("Mon Jan 01 -000500 00:00:00 GMT+0000"));
    ,
        \\2020-01-01T05:00:00.000Z 2019-12-31T19:00:00.000Z 2020-01-01T00:00:00.000Z
        \\NaN -000500-01-01T00:00:00.000Z
        \\
    );
}

test "array length assignment compares its two conversions (ArraySetLength)" {
    try helpers.expectPrints(
        \\const r = (f) => { try { return String(f()); } catch (e) { return e.constructor.name; } };
        \\const seq = (...xs) => { let i = 0; return { valueOf() { return xs[i++]; } }; };
        \\print(
        \\  r(() => { const a = [1, 2, 3, 4]; a.length = seq(3, 2); return a.length; }),
        \\  r(() => { const a = [1, 2, 3, 4]; a.length = seq(2, 2); return a.length; }),
        \\  r(() => { const a = []; Object.defineProperty(a, "length", { value: seq(3, 2) }); return a.length; }),
        \\  r(() => { const a = []; Reflect.set(a, "length", seq(5, 4)); return a.length; }),
        \\  r(() => { const a = [1]; a.length = seq(-0, 0); return a.length; }));
    ,
        \\RangeError 2 RangeError RangeError 0
        \\
    );
}

test "Array length conversion runs inside [[DefineOwnProperty]] (proxies, defineProperties order)" {
    try helpers.expectPrints(
        \\const two = { valueOf() { return 2; } };
        \\const a = [1, 2, 3]; new Proxy(a, {}).length = two;
        \\const b = [1, 2, 3]; Object.defineProperty(new Proxy(b, {}), "length", { value: two });
        \\const log = [];
        \\Object.defineProperties([], { length: { value: { valueOf() { log.push("valueOf"); return 0; } } }, x: { get value() { log.push("x.value"); return 1; } } });
        \\let n = 0; const v = { valueOf() { n++; return 3; } };
        \\const p = new Proxy([1, 2, 3], { getOwnPropertyDescriptor() { return { value: v, writable: true, enumerable: false, configurable: false }; } });
        \\print(a.length, b.length, log.join(), Object.getOwnPropertyDescriptor(p, "length").value === v, n);
    ,
        \\2 2 x.value,valueOf,valueOf true 0
        \\
    );
}

test "%RegExpStringIteratorPrototype% is one per realm; literals may hold lone surrogates" {
    try helpers.expectPrints(
        \\const p1 = Object.getPrototypeOf("a".matchAll(/a/g)), p2 = Object.getPrototypeOf("a".matchAll(/a/g));
        \\const savedNext = p1.next;
        \\try {
        \\  p1.next = function () { return { done: true, value: undefined }; };
        \\  print(p1 === p2, [..."aa".matchAll(/a/g)].length);
        \\} finally {
        \\  p1.next = savedNext;
        \\}
        \\print(eval("'\ud800'").charCodeAt(0).toString(16), eval("`\udc00`").length, Function("return '\ud800x'")().length);
    ,
        \\true 0
        \\d800 1 2
        \\
    );
}

test "%AsyncIteratorPrototype%[@@asyncDispose] resolves return()'s result through PromiseResolve" {
    try helpers.expectPrints(
        \\const d = Object.getPrototypeOf(Object.getPrototypeOf(async function* () {}.prototype))[Symbol.asyncDispose];
        \\const out = [];
        \\const show = (tag, ret) => d.call({ return() { return ret; } }).then((v) => out.push(tag + ":" + v), (e) => out.push(tag + ":" + e.constructor.name));
        \\(async () => {
        \\  await show("5", 5);
        \\  await show("p", Promise.resolve(42));
        \\  await show("then", { then(_, rej) { rej(new RangeError()); } });
        \\  print(out.join());
        \\})();
    ,
        \\5:undefined,p:undefined,then:RangeError
        \\
    );
}

test "a function declared by direct eval inside catch binds in the variable environment" {
    try helpers.expectPrints(
        \\globalThis.out = [];
        \\(0, eval)(`
        \\out.push((function(){ try { throw 1 } catch (e) { eval("function e(){}"); var inside = typeof e; } return [inside, typeof e].join("/"); })());
        \\out.push((function(){ try { throw 1 } catch (e) { { eval("async function e(){}"); } var inside = typeof e; } return [inside, typeof e].join("/"); })());
        \\out.push((function(){ try { throw 1 } catch (e) { eval("var e = 2"); var inside = e; } return [inside, typeof e].join("/"); })());
        \\`);
        \\print(out.join(" "));
    ,
        \\number/function number/function 2/undefined
        \\
    );
}

test "a blocked Array length shrink names the non-deletable element, not a read-only length" {
    try helpers.expectPrints(
        \\"use strict";
        \\const a = [1, 2, 3]; Object.seal(a);
        \\let m1; try { a.length = 0; } catch (e) { m1 = e.message; }
        \\const c = [1]; Object.defineProperty(c, "length", { writable: false });
        \\let m2; try { c.length = 0; } catch (e) { m2 = e.message; }
        \\print(m1, a.length, "|", m2);
    ,
        \\cannot delete a non-configurable array element 3 | 'length' is read-only
        \\
    );
}

test "parser: label chains, yield ASI, static-block prefixes, escaped names, non-u astral class ranges" {
    try helpers.expectPrints(
        \\const P = (s) => { try { (0, eval)("throw 0;\n" + s); return "ok"; } catch (e) { return e === 0 ? "ok" : e.name; } };
        \\print(P("l: l2: while (0) continue l;"), P("l: l2: { continue l; }"), P("l: m: l: ;"),
        \\  P("class C { static async {} }"), P("class C { static * {} }"),
        \\  P("({l\\u0065t})"), P("var {yi\\u0065ld} = {}"), P("class l\\u0065t {}"),
        \\  P("async function f(){ (function \\u0061wait(){}) }"), P("function* gg(){ (function yi\\u0065ld(){}) }"),
        \\  P("/[😀-😁]/"), P("/[a-😀]/"));
        \\const g = (0, eval)("(function*(){ var x = 5; x = yield\n+1; return x; })"); const it = g(); it.next();
        \\const G = (s) => { try { (0, eval)("(function*(){ throw 0;\n" + s + "\n})"); return "ok"; } catch (e) { return e === 0 ? "ok" : e.name; } };
        \\print(it.next(9).value, G("yield\n? 1 : 2"), G("yield\n/re/"));
        \\print(/^[😀-\uffff]$/.test("\ude50"), /^[a-😀]$/.test("\ud800"), /^[a-😀]$/.test("\ude01"));
        \\const r = [];
        \\outer: inner: for (let i = 0; i < 2; i++) { for (let j = 0; j < 2; j++) { if (j == 1) continue outer; r.push(i + "" + j); } }
        \\print(r.join());
    ,
        \\ok SyntaxError SyntaxError SyntaxError SyntaxError ok ok SyntaxError ok ok SyntaxError ok
        \\9 SyntaxError ok
        \\true true false
        \\00,10
        \\
    );
}

test "minor collections drop WeakMap entries whose keys died young" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    // Under ZJS_GC_STRESS every safepoint collects, so a tenth of the keys
    // (and of the bound) shows the same thing without the 67 s it took.
    const scale: usize = if (core.gc.forensics.stressing()) 10 else 1;
    const count = 200000 / scale;
    const step = 50000 / scale;
    var source_buffer: [256]u8 = undefined;
    _ = try js.eval(try std.fmt.bufPrint(&source_buffer,
        \\globalThis.wm = new WeakMap();
        \\globalThis.kept = [];
        \\for (let i = 0; i < {d}; i++) {{
        \\  const key = {{}};
        \\  wm.set(key, i);
        \\  if (i % {d} === 0) kept.push(key);
        \\}}
    , .{ count, step }));
    // Allocation-triggered minors run during the loop; no major is needed
    // for the dead entries to go. The kept keys still map to their values.
    try std.testing.expect(js.runtime.gcDetailedStats().counters.weak_ref_count < 20000 / scale);
    var check_buffer: [192]u8 = undefined;
    _ = try js.eval(try std.fmt.bufPrint(&check_buffer, "if (kept.map((k) => wm.get(k)).join() !== '0,{d},{d},{d}') throw new Error('lost a live entry');", .{ step, 2 * step, 3 * step }));
}

test "array element storage collects before failing a tight heap limit" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const usage = js.runtime.memoryUsage();
    js.runtime.setMemoryLimit(usage.heap_bytes + 256 * 1024);
    defer js.runtime.setMemoryLimit(null);
    // Each array is garbage after its iteration: the limit admit has to run
    // its collection retry for element storage as it does for objects.
    _ = try js.eval(
        \\var ok = 0;
        \\for (var j = 0; j < 400; j++) { var x = new Array(1000).fill(j); ok++; }
        \\if (ok !== 400) throw new Error("only " + ok);
    );
}

/// Evaluate `source` and run its jobs under a heap limit `headroom` bytes
/// above what the engine already holds, then `verdict` without the limit.
fn evalUnderHeapLimit(source: []const u8, headroom: usize, verdict: []const u8) !void {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    js.runtime.setMemoryLimit(js.runtime.memoryUsage().heap_bytes + headroom);
    defer js.runtime.setMemoryLimit(null);
    _ = try js.eval(source);
    try js.runJobs();
    js.runtime.setMemoryLimit(null);
    _ = try js.eval(verdict);
}

/// What every out-of-memory script below ends with: the error was the
/// catchable one, and the heap it filled is free again.
const after_out_of_memory =
    \\
    \\if (!(caught instanceof InternalError)) throw new Error("caught " + caught);
    \\var room = [];
    \\for (var i = 0; i < 2000; i++) room.push({ i: i });
;

test "an allocation failure inside a try block reaches that block's handler" {
    // Each loop fills the heap through a different opcode's own allocation,
    // in the frame that holds the handler. The headrooms move the limit, so
    // different allocations of a loop are the one that fails. The handler
    // allocates nothing, and what it caught is read with the limit lifted.
    const fills = [_][]const u8{
        "keep = []; for (;;) keep[n++] = n;",
        "keep = []; for (;;) keep[n++] = {};",
        "keep = {}; for (;;) keep[n++] = n;",
        "for (;;) keep = { call: function () {}, next: keep };",
        "keep = []; for (;;) keep.push(function () {});",
        "keep = []; for (;;) keep.push(class { method() {} });",
        "var dense = new Array(64).fill(0); for (;;) for (var key in dense) keep = { key: key, next: keep };",
        "var map = new Map([[1, 2], [3, 4]]); for (;;) for (var pair of map) keep = { pair: pair, next: keep };",
        "for (;;) keep = { text: `v${n++}`, next: keep };",
    };
    inline for (fills) |fill| {
        for ([_]usize{ 256 * 1024, 260 * 1024 + 8, 300 * 1024 + 40 }) |headroom| {
            try evalUnderHeapLimit(
                "var keep = null, n = 0, caught = null;\ntry { " ++ fill ++ " } catch (error) { keep = null; caught = error; }",
                headroom,
                "if (!(caught instanceof InternalError)) throw new Error('caught ' + caught);",
            );
        }
    }
}

test "a script that catches out of memory can allocate again" {
    // The handler runs with the heap full of what the script just dropped.
    // The next collection has to free it: nothing the failed code left on
    // the native stack or in a register may still name it.
    const scripts = [_][]const u8{
        // In the frame that filled the heap.
        "var head = null; try { for (;;) head = { next: head }; } catch (error) { head = null; caught = error; }",
        "(function () { var head = null; try { for (;;) head = { next: head }; } catch (error) { head = null; caught = error; } })();",
        // In its caller, with and without a native frame between.
        "function fill() { var head = null; for (;;) head = { next: head }; } try { fill(); } catch (error) { caught = error; }",
        "try { [1].forEach(function () { var head = null; for (;;) head = { next: head }; }); } catch (error) { caught = error; }",
        // In a generator, and through a finally block.
        "function* run() { var head = null; try { for (;;) head = { next: head }; } catch (error) { head = null; caught = error; } } run().next();",
        "(function () { var head = null; try { try { for (;;) head = { next: head }; } finally { head = null; } } catch (error) { caught = error; } })();",
        // Again and again.
        "for (var round = 0; round < 4; round++) { var head = null; try { for (;;) head = { next: head, round: [round] }; } catch (error) { head = null; caught = error; } }",
    };
    inline for (scripts) |script| {
        try evalUnderHeapLimit("var caught = null;\n" ++ script ++ after_out_of_memory, 512 * 1024, "");
    }
}

test "an async function that catches out of memory can allocate again" {
    // The handler is a later job than the failure.
    try evalUnderHeapLimit(
        \\var caught = null, failed;
        \\async function fill() { var head = null; await null; for (;;) head = { next: head }; }
        \\async function awaited() {
        \\  try { await fill(); } catch (error) { caught = error; }
    ++ after_out_of_memory ++
        \\
        \\}
        \\async function own() {
        \\  var head = null;
        \\  caught = null;
        \\  try { await null; for (;;) head = { next: head }; } catch (error) { head = null; caught = error; }
    ++ after_out_of_memory ++
        \\
        \\}
        \\awaited().then(own).catch(function (error) { failed = error; });
    , 512 * 1024, "if (failed !== undefined) throw failed;");
}

test "AsyncIterator.prototype[Symbol.asyncDispose] rejects a non-callable return with a message" {
    try helpers.expectPrints(
        \\const proto = Object.getPrototypeOf(Object.getPrototypeOf(Object.getPrototypeOf((async function* () {})())));
        \\proto[Symbol.asyncDispose].call({ return: 1 }).catch((e) => print(e.name + ":" + e.message));
    ,
        \\TypeError:not a function
        \\
    );
}

test "assigning a global const from a nested scope throws a read-only TypeError with a message" {
    try helpers.expectPrints(
        \\const c1 = 1;
        \\const message = (f) => { try { f(); return "no throw"; } catch (e) { return e.name + ":" + e.message; } };
        \\print(message(function () { c1 = 2; }));
        \\print(message(function () { c1++; }));
        \\print(message(function () { [c1] = [3]; }));
        \\print(message(() => eval("c1 = 4")));
        \\print(message(() => (0, eval)("c1 += 5")));
        \\print(message(() => new Function("c1 = 6")()));
        \\print((function () { try { c1 = 7; } catch (e) { return "caught " + e.message; } })(), c1);
    ,
        \\TypeError:'c1' is read-only
        \\TypeError:'c1' is read-only
        \\TypeError:'c1' is read-only
        \\TypeError:'c1' is read-only
        \\TypeError:'c1' is read-only
        \\TypeError:'c1' is read-only
        \\caught 'c1' is read-only 1
        \\
    );
}

test "an inlined constructor site reached by super() keeps the subclass as new.target" {
    // `new Base(a, b)` and `super(a, b)` share one call_constructor shape and
    // callee; once the site is specialized, the fused create-this must not
    // build the super() instance from Base.prototype.
    try helpers.expectPrints(
        \\function Base(a, b) { this.a = a; this.b = b; }
        \\class D extends Base { constructor(a, b) { const t = new Base(a, b); super(a, b); this.t = t; } }
        \\let bad = 0;
        \\for (let i = 0; i < 50; i++) {
        \\    const d = new D(i, i);
        \\    if (!(d instanceof D) || d.a !== i || !(d.t instanceof Base) || d.t instanceof D) bad++;
        \\}
        \\print(bad);
    ,
        \\0
        \\
    );
}

test "an inlined constructor site never runs a collected callee's body for a new function" {
    // The specialized site guards on the callee object's address. Once that
    // callee died, a fresh function allocated at the same address used to pass
    // the guard and run the old inlined body (this.x = a instead of b).
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval(
        \\function mk(k) { return k ? function (a, b) { this.x = a; } : function (a, b) { this.x = b; }; }
        \\function site(F, i) { return new F(i, -i); }
        \\let F = mk(1);
        \\for (let i = 0; i < 200; i++) site(F, i);
        \\F = null; $262.gc(); $262.gc();
        \\for (let round = 0; round < 3000; round++) {
        \\    if (site(mk(0), 5).x !== -5) throw new Error("stale inlined callee at round " + round);
        \\    if (round % 50 === 0) $262.gc();
        \\}
    );
    try std.testing.expect(!js.context.hasException());
}

test "Uint8Array.prototype.setFromHex checks odd length in code units, not UTF-8 bytes" {
    // FromHex step 3 rejects an odd code-unit length before writing; an even
    // length writes whole pairs up to the first non-hexit.
    try helpers.expectPrints(
        \\for (const s of ["aaé", "aaĀb", "aaÿ", "𝒜a"]) {
        \\    const u = new Uint8Array(4);
        \\    let r;
        \\    try { u.setFromHex(s); r = "ok"; } catch (e) { r = e.name; }
        \\    print(s.length, r, Array.from(u).join());
        \\}
    ,
        \\3 SyntaxError 0,0,0,0
        \\4 SyntaxError 170,0,0,0
        \\3 SyntaxError 0,0,0,0
        \\3 SyntaxError 0,0,0,0
        \\
    );
}

test "user code run by ArrayBuffer and DataView methods keeps the host output" {
    // The `.buffer` record domain used to drop the host writer, so a print()
    // from a valueOf/species callback inside these builtins went nowhere.
    try helpers.expectPrints(
        \\const v = (tag, n) => ({ valueOf() { print(tag); return n; } });
        \\const dv = new DataView(new ArrayBuffer(8));
        \\dv.getInt8(v("get", 0));
        \\dv.setInt8(0, v("set", 1));
        \\const ab = new ArrayBuffer(8, { maxByteLength: 16 });
        \\ab.resize(v("resize", 4));
        \\ab.slice(v("slice", 0));
        \\ab.transfer(v("transfer", 2));
        \\new SharedArrayBuffer(4, { maxByteLength: 8 }).grow(v("grow", 6));
    ,
        \\get
        \\set
        \\resize
        \\slice
        \\transfer
        \\grow
        \\
    );
}

test "an async generator that keeps catching failed awaits does not grow the native stack" {
    // A failed await/yield setup re-enters the body with a throw completion;
    // doing that by recursion overflowed after a few thousand iterations.
    try expectModuleGraphPrints(&.{},
        \\const bad = Promise.resolve();
        \\Object.defineProperty(bad, "constructor", { get() { throw 0; } });
        \\async function* g(n) {
        \\    let c = 0;
        \\    for (let i = 0; i < n; i++) { try { await bad; } catch { c++; } }
        \\    for (let i = 0; i < n; i++) { try { yield bad; } catch { c++; } }
        \\    yield c;
        \\}
        \\print((await g(20000).next()).value);
        \\// Every D after the first hands back a non-callable `then`, so finally's
        \\// PromiseResolve result cannot be chained.
        \\let made = 0;
        \\class D extends Promise {
        \\    constructor(ex) {
        \\        super((res, rej) => ex(res, (e) => { print(e.name + ":" + e.message); rej(e); }));
        \\        if (++made > 1) return { then: 1 };
        \\    }
        \\}
        \\const p = Promise.resolve(1);
        \\p.constructor = D;
        \\p.finally(() => {});
        \\await null; await null; await null;
    ,
        \\40000
        \\TypeError:not a function
        \\
    );
}

test "an assignment to a parameter inside a later default is visible to the body" {
    // FunctionDeclarationInstantiation: the body sees each parameter's value
    // as of the end of the parameter list (the default runs against the
    // parameter environment's binding).
    try helpers.expectPrints(
        \\function f(a, b = (a = 9)) { return a; }
        \\function f3(a, b = a = 9, c = a) { return [a, b, c].join(); }
        \\function f7(a, b = (a = 9)) { var a; return a; }
        \\function f11(a, b = eval("a = 7")) { return a; }
        \\function f12(a, { x } = (a = 2, { x: a })) { return [a, x].join(); }
        \\print(f(1), f3(1), f7(1), f11(1), f12(1));
    ,
        \\9 9,9,9 9 7 2,2
        \\
    );
}

test "lexer edge cases: long legacy octal, private name trivia, escaped surrogates, LS line numbers" {
    try helpers.expectPrints(
        "const message = (src) => { try { return String((0, eval)(src)); } catch (e) { return e.name; } };\n" ++
            // 60 legacy octal digits used to overflow a u128 accumulator.
            "print(message('0' + '7'.repeat(60)));\n" ++
            // U+00A0 / U+2028 after a private name are trivia, not identifier parts.
            "print(message('class A { #a = 1; m() { return this.#a\\u00a0; } } new A().m()'));\n" ++
            "print(message('class B { #b = 2; m() { return this.#b\\u2028; } } new B().m()'));\n" ++
            // Each identifier escape must be one code point: a surrogate pair of escapes is not.
            "print(message('var \\\\uD835\\\\uDC00 = 1'));\n" ++
            "print(message('\"\\\\uD835\\\\uDC00\".length'));\n" ++
            // A raw U+2028 inside a template ends a line for diagnostics.
            "try { (0, eval)('x = `a\\u2028b`\\n@'); } catch (e) { print(e.lineNumber); }\n",
        "1.532495540865889e+54\n1\n2\nSyntaxError\n2\n3\n",
    );
}

test "arrow and destructuring lookahead reads a regexp after a statement's paren or block" {
    try helpers.expectPrints(
        \\var f1 = (s = function (t) { if (t) /[(]/.test(t); return 1; }) => s(0);
        \\var f2 = (s = function (t) { {} /[(]/g; while (0) /"/; return 2; }) => s(0);
        \\var g; [g = function (t) { if (t) /[\]]/.test(t); }] = [];
        \\({ h = function (t) { if (t) /[}]/.test(t); } } = {});
        \\var f3 = (a = (8) / 2, b = [4][0] / 2) => a + b;
        \\print(f1(), f2(), typeof g, typeof h, f3());
    ,
        \\1 2 function function 6
        \\
    );
}

test "a parenthesized expression before a conditional or case colon is not a typed-arrow head" {
    // TypeScript's `(x): T => e` lookahead must stay off wherever a `:` can
    // follow: the then-branch of `?:` (including arrow bodies, assignments
    // and yield operands nested in it) and a case test.
    try helpers.expectPrints(
        \\var a = 0, c = 3, d, x, z;
        \\print(typeof (a ? x => (1) : z => "w"), typeof (a ? x = (c) : d => 0));
        \\print(typeof (a ? async () => (z) : d => 0), typeof (a ? x => y => (z) : d => 0));
        \\function* g(a) { return a ? yield (2) : d => 0; }
        \\print(typeof g(0).next().value);
        \\switch (1) { case (1): var k = (b) => 3; print(k()); }
    ,
        \\function function
        \\function function
        \\function
        \\3
        \\
    );
}

test "import specifiers named as, and reserved-word import attribute keys, parse" {
    try expectModuleGraphPrints(&.{
        .{ .specifier = "./y.mjs", .path = "/fixture/y.mjs", .source = "export const type = 7;" },
        .{ .specifier = "./z.mjs", .path = "/fixture/z.mjs", .source = "import v from \"./y.mjs\" with { if: \"x\" };" },
    },
        \\import { type as as } from "./y.mjs";
        \\export { as as type2 };
        \\print(as);
        \\// `if` parses as an AttributeKey; the host then rejects the unknown key.
        \\try { await import("./z.mjs"); } catch (e) { print(e.message); }
    ,
        \\7
        \\import attribute 'if' is not supported
        \\
    );
}

test "a direct eval's Annex B function copy targets the variable environment, not a catch or with" {
    // B.3.2.3: the copy is genv.SetMutableBinding on the caller's variable
    // environment; it must not resolve through a same-named catch parameter
    // or a `with` object the eval runs inside (an eval `var` still does).
    try helpers.expectPrints(
        \\(function () { try { throw 0; } catch (e) { eval("{ function e() {} }"); print(typeof e); } print(typeof e); })();
        \\(function () { var o = { f: 1 }; with (o) eval("{ function f() {} }"); print(typeof o.f, typeof f); })();
        \\(function () { try { throw 0; } catch (e) { eval("var e = 5"); print(e); } print(e); })();
        \\(function () { eval("{ function g() { return 1; } }"); print(g()); })();
    ,
        \\number
        \\function
        \\number function
        \\5
        \\undefined
        \\1
        \\
    );
}

test "global identifier resolution asks a proxy prototype has before typeof and delete" {
    // ResolveBinding runs HasProperty on the global object: `typeof` of an
    // unresolvable name is "undefined" without a [[Get]], and `delete` sees
    // the `has` trap and its exceptions. Expected output is node's.
    try helpers.expectPrints(
        \\var savedProto = Object.getPrototypeOf(globalThis);
        \\var log = [];
        \\try {
        \\Object.setPrototypeOf(globalThis, new Proxy({}, {
        \\  has(t, k) { if (k === 'zq' || k === 'boom' || k === 'zz') log.push('has:' + k); if (k === 'boom') throw new RangeError('b'); return false; },
        \\  get(t, k) { if (k === 'zq' || k === 'boom' || k === 'zz') log.push('get:' + k); return 1; },
        \\}));
        \\function t(f) { try { return String(f()); } catch (e) { return e.constructor.name; } }
        \\print(t(() => typeof zq), log.join()); log = [];
        \\print(t(function () { 'use strict'; return typeof zq; }), log.join()); log = [];
        \\print(t(() => typeof boom), log.join()); log = [];
        \\print(t(() => delete boom), log.join()); log = [];
        \\print(t(() => delete zz), log.join()); log = [];
        \\print(t(() => zq), log.join()); log = [];
        \\} finally {
        \\  Object.setPrototypeOf(globalThis, savedProto);
        \\}
    ,
        \\undefined has:zq
        \\undefined has:zq
        \\RangeError has:boom
        \\RangeError has:boom
        \\true has:zz
        \\ReferenceError has:zq
        \\
    );
}

test "a private brand check in a nested class field initializer names the enclosing class's field" {
    // The class-body prescan declares only a `#x` that starts an element;
    // `v = #x in o` inside a nested class used to declare a phantom `#x`
    // there and fail to compile. Expected output is node's.
    try helpers.expectPrints(
        \\class O {
        \\  #x;
        \\  static I = class { v = #x in {}; w = () => #x in this; u = #x in new O(); };
        \\  static J = class { static v = #x in O; };
        \\}
        \\var i = new O.I();
        \\print(i.v, i.w(), i.u, O.J.v);
        \\class A { #a = 1
        \\  #b = 2; static #s
        \\  get #g() { return this.#a } set #g(v) {} async #am() {} *#gm() {} static async *#sg() {}
        \\  v = 1
        \\  #c = this.#a + this.#b
        \\  m() { return [this.#a, this.#b, this.#c, this.#g, #s in A, #am in this, #gm in this, #sg in A] }
        \\}
        \\print(new A().m().join());
        \\try { eval('class B { v = #nope in {} }'); } catch (e) { print(e.constructor.name); }
    ,
        \\false false true false
        \\1,2,3,1,true,true,true,true
        \\SyntaxError
        \\
    );
}

test "super() inside a nested class's computed key initializes the constructor's class" {
    // Each class's `<class_fields_init>` binding is its own; a nested class
    // defined in a derived constructor used to shadow the constructor's, so
    // super() there installed the nested class's fields. Expected is node's.
    try helpers.expectPrints(
        \\class P { constructor() { this.p = 1; } }
        \\class D extends P {
        \\  dField = 'D'; #dp;
        \\  constructor() {
        \\    let f;
        \\    class I { [(f = () => super(), 'k')] = 1; iField = 'I'; #ip; static has(o) { return #ip in o; } }
        \\    f(); this.hasIp = I.has(this);
        \\  }
        \\  static hasDp(o) { return #dp in o; }
        \\}
        \\var d = new D(); print(JSON.stringify(d), D.hasDp(d));
        \\class E extends P { e = 2; constructor() { class I { [super()] = 1 } } }
        \\print(JSON.stringify(new E()));
        \\class F extends P { f = 3; constructor() { eval('super()'); } }
        \\print(JSON.stringify(new F()));
        \\class G { g = 4; constructor() { class H extends P { h = 5; constructor() { (() => super())(); } } this.inner = JSON.stringify(new H()); } }
        \\print(JSON.stringify(new G()));
    ,
        \\{"p":1,"dField":"D","hasIp":false} true
        \\{"p":1,"e":2}
        \\{"p":1,"f":3}
        \\{"g":4,"inner":"{\"p\":1,\"h\":5}"}
        \\
    );
}

test "typed array writes convert each value even after the target went out of bounds" {
    // TypedArraySetElement converts before it checks the index, so a value
    // whose ToNumber/ToBigInt throws still throws once an earlier valueOf
    // detached or shrank the target. Expected output is node's.
    try helpers.expectPrints(
        \\function t(f) { try { f(); return 'ok'; } catch (e) { return e.constructor.name; } }
        \\print(t(() => { const a = new BigInt64Array(4); a.set([{ valueOf() { a.buffer.transfer(); return 1n; } }, 2]); }));
        \\print(t(() => { const u = new Int8Array(4); u.set([{ valueOf() { u.buffer.transfer(); return 1; } }, Symbol()]); }));
        \\print(t(() => { const b = new ArrayBuffer(32, { maxByteLength: 32 }), w = new BigInt64Array(b); w.set([{ valueOf() { b.resize(8); return 1n; } }, 2n, 'zz']); }));
        \\print(t(() => { let ta; function C() { ta = new Int8Array(4); return ta; } Int8Array.of.call(C, { valueOf() { ta.buffer.transfer(); return 1; } }, Symbol()); }));
        \\print(t(() => { const a = new Int8Array(2); a.set([{ valueOf() { a.buffer.transfer(); return 1; } }, 2]); }));
    ,
        \\TypeError
        \\TypeError
        \\SyntaxError
        \\TypeError
        \\ok
        \\
    );
}

test "for-in visits a prototype key whose shadowing own key was deleted before it was reached" {
    // A key deleted before it is reached is not processed (§14.7.5.9), so it
    // hides no prototype key of the same name. Expected output is node's.
    try helpers.expectPrints(
        \\var p = { b: 2 }, o = Object.create(p); o.a = 1; o.b = 1; var r = [];
        \\for (var k in o) { r.push(k); if (k == 'a') delete o.b; } print(r.join());
        \\var p2 = { b: 2 }, p1 = Object.create(p2); p1.a = 1; p1.b = 1; var o2 = Object.create(p1); r = [];
        \\for (var k in o2) { r.push(k); if (k == 'a') delete p1.b; } print(r.join());
        \\var q = { b: 2 }, o3 = Object.create(q); o3.b = 1; o3.a = 1; r = [];
        \\for (var k in o3) { r.push(k); if (k == 'b') delete o3.b; } print(r.join());
    ,
        \\a,b
        \\a,b
        \\b,a
        \\
    );
}

test "deep recursion through native callbacks allocates every frame chunk it skips" {
    // Each callback level pushes a lean entry that counts toward the
    // machine's depth without a chunk slot, so a run of them moved the next
    // slot past chunks never allocated (a Debug assertion, an undefined
    // chunk pointer in release builds).
    try helpers.expectPrints(
        \\function mk(d) { let n = { c: [] }, r = n; for (let i = 0; i < d; i++) { let m = { c: [] }; n.c.push(m); n = m; } return r; }
        \\function walk(n) { return 1 + n.c.map(walk).reduce((a, b) => a + b, 0); }
        \\for (const d of [50, 100, 150, 200, 300, 600]) { try { walk(mk(d)); } catch (e) { if (!(e instanceof InternalError)) throw e; } }
        \\print('ok');
    ,
        \\ok
        \\
    );
}

test "JavaScript sources read a < b > (c) as comparisons and reject a postfix !" {
    // Only TypeScript sources take the generic-call and non-null meanings.
    try helpers.expectPrints(
        \\var a = 1, b = 2, c = 3, f = (x) => x;
        \\function t(s) { try { return String(eval(s)); } catch (e) { return e.constructor.name; } }
        \\print(t('1 < 2 > ({})'), t('a < b > (c)'), t('[a < b, c > (a)]'), t('f < b > (c)'), t('new Object < b > (c)'));
        \\print(t('1!+1'), t('a!'), t('a! == 1'));
    ,
        \\false false true,true false false
        \\SyntaxError SyntaxError SyntaxError
        \\
    );
    try helpers.expectPrintsTs(
        \\function f<T>(x: T): T { return x; }
        \\class K<T> { v = 7; }
        \\const n: number | null = 3;
        \\print(f<number>(5), new K<string>().v, n! + 1, typeof f<string>);
    ,
        \\5 7 4 function
        \\
    );
}

test "a regexp literal may follow a block or a statement head inside a class body" {
    try helpers.expectPrints(
        \\const out = [], name = "a.min.js";
        \\class X {
        \\  #p = 1;
        \\  a(c) { if (c) { out.push("b"); }/^.+[.-]min\.js$/.test(name) ? out.push("yes") : out.push("no"); return this.#q(); }
        \\  #q() { return this.#p; }
        \\  b(c) { while (c) { c--; }/\}\)\]/.test("})]") && out.push("w"); for (; c < 1; c++) {}/[/}]\//.test("}/") && out.push("f"); return c / 2 / 1; }
        \\  c(c) { const x = {v: 4} / 2; const y = (c) / 2 / 1; try {} finally {}/\\/.test("\\") && out.push("t"); return [x, y].join(); }
        \\  d() { if (1)/\//.test("/") && out.push("i"); if (0) {} else {}/\{/.test("{") && out.push("e"); }
        \\  e(c) { switch (c) { case 1: {} }/\./.test(".") && out.push("s"); return c++ / 2 / 1; }
        \\  static s = /[}]/.test("}");
        \\  #late() { return 7; } callLate() { return this.#late(); }
        \\}
        \\const x = new X(); print(x.a(1), x.b(1), x.c(4), x.e(1), X.s, x.callLate()); x.d(); print(out.join());
    ,
        \\1 0.5 NaN,2 0.5 true 7
        \\b,yes,w,f,t,s,i,e
        \\
    );
}

test "frozen objects do not pile up in the shape registry hash" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval("var keep = [];");
    const before = js.runtime.shapes.shape_hash_count;
    // Each object stays alive, so a collection cannot hide a leak. Freezing
    // edits the object's own shape in place; that shape has to leave the
    // registry hash first, or every one of them stays linked under the
    // unfrozen layout's key and later objects of that layout walk them all.
    _ = try js.eval("for (let i = 0; i < 4000; i++) keep.push(Object.freeze({ a: i, b: i }));");
    try std.testing.expect(js.runtime.shapes.shape_hash_count < before + 64);
    _ = try js.eval("for (let i = 0; i < 4000; i++) { const o = { a: i, b: i }; Object.defineProperty(o, 'a', { writable: false }); keep.push(o); }");
    try std.testing.expect(js.runtime.shapes.shape_hash_count < before + 64);
}

test "class bodies are pre-scanned only when they can declare a private name" {
    try helpers.expectPrints(
        \\const out = [];
        \\class A { m() { return {a: {b: 1}}; } n() { return "}" + '}' + "\"}"; } /* } */ // }
        \\  o() { return 1; } #late = 5; get l() { return this.#late; } }
        \\out.push(new A().l, new A().n());
        \\class B { m() { return 4 / 2; } #x = 1; x() { return this.#x; } } out.push(new B().x());
        \\class C { m() { return `}${1}`; } #y = 2; y() { return this.#y; } } out.push(new C().y());
        \\class D { m() { return "#"; } z() { return 3; } } out.push(new D().m());
        \\class E { m() { class F { #f = 7; f() { return this.#f; } } return new F().f(); } } out.push(new E().m());
        \\class G { a() { return {}; } } class H { #h = 8; h() { return this.#h; } } out.push(new H().h());
        \\class I { m() { return 1; } } class J { static #j = 9; static j() { return J.#j; } } out.push(J.j());
        \\try { eval("class K { m() { return this.#k; } }"); } catch (e) { out.push(e.constructor.name); }
        \\class L { m() { return '\
        \\}'; } #l = 10; l() { return this.#l; } } out.push(new L().l());
        \\class M { ["a}"]() { return 1; } m(a) { return a<!1; } #m = 11; mm() { return this.#m; } } out.push(new M().mm(), new M()["a}"]());
        \\class N { static of(x) { return x; } static readonly = 1; override() { return 2; } constructor(x, y = () => this.#n) { this.f = y; } #n = 3; }
        \\out.push(N.of(5), N.readonly, new N().override(), new N().f());
        \\print(JSON.stringify(out));
    ,
        \\[5,"}}\"}",1,2,"#",7,8,9,"SyntaxError",10,11,1,5,1,2,3]
        \\
    );
}

test "BigInt operator results keep their value across the inline-cell size boundary" {
    // Results up to 64 limbs are copied into one inline cell and longer ones
    // keep the library allocation; long division keeps its scratch on the
    // stack below 64 combined limbs. Walk sizes across both thresholds and
    // check each result through an independent identity.
    try helpers.expectPrints(
        \\const out = [];
        \\for (const bits of [70n, 640n, 2000n, 4032n, 4096n, 4160n, 9000n]) {
        \\  const a = (1n << bits) + 0x1234_5678_9abc_def1n;
        \\  const b = (1n << (bits / 3n)) + 0xfedcba987n;
        \\  const q = a / b, r = a % b;
        \\  let ok = q * b + r === a && r >= 0n && r < b;
        \\  ok = ok && (a + b) - b === a && (a - b) + b === a;
        \\  ok = ok && ((a << 13n) >> 13n) === a && (-a) % b === -r;
        \\  ok = ok && (a % 1000003n) === BigInt(a.toString()) % 1000003n;
        \\  ok = ok && (a ^ b ^ b) === a && (a | 0n) === a && (a & a) === a;
        \\  out.push(ok);
        \\}
        \\// Survives collections between creation and use.
        \\const kept = [];
        \\for (let i = 0n; i < 3000n; i++) kept.push(((1n << 200n) + i) % ((1n << 130n) + 3n));
        \\let same = true;
        \\for (let i = 0n; i < 3000n; i++) same = same && kept[Number(i)] === ((1n << 200n) + i) % ((1n << 130n) + 3n);
        \\out.push(same, (2n ** 64n) / 3n === 6148914691236517205n, (2n ** 64n) % 0xffffffffffffffffn === 1n);
        \\print(JSON.stringify(out));
    ,
        \\[true,true,true,true,true,true,true,true,true,true]
        \\
    );
}

test "split finds separators on both sides of the short scalar probe" {
    try helpers.expectPrints(
        \\const far = "a".repeat(15) + "," + "b".repeat(16) + "," + "c".repeat(17) + "," + "d".repeat(40) + ",";
        \\const out = [far.split(",").map(s => s.length), "x,,y".split(","), ",".split(","), "abc".split(",")];
        \\out.push(("é".repeat(20) + "," + "ü").split(",").map(s => s.length), "aābāc".split("ā"));
        \\out.push("one--two--three".split("--"), ("k".repeat(30) + "--" + "v").split("--").map(s => s.length));
        \\out.push(far.indexOf(","), far.indexOf(",", 16), far.indexOf("d"), far.indexOf("z"), "a-b-c-d".replaceAll("-", "+"));
        \\print(JSON.stringify(out));
    ,
        \\[[15,16,17,40,0],["x","","y"],["",""],["abc"],[20,1],["a","b","c"],["one","two","three"],[30,1],15,32,51,-1,"a+b+c+d"]
        \\
    );
}

test "String wrapper index properties are deferred without changing what the object looks like" {
    // Boxing a string creates only `length`; the per-code-unit properties
    // are served from the wrapped string and created on first need. Every
    // observation below was recorded from a reference engine that creates
    // them eagerly.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const J = (v) => { try { return JSON.stringify(v); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const mk = () => new String("aébc");
        \\function sloppy() { return this; }
        \\const box = () => sloppy.call("xyz");
        \\// reads
        \\out.push(mk()[0], mk()[1], mk()[3], mk()[4], mk()["2"], mk()[-1], mk()["01"], mk().length, typeof box(), box()[2], box().length);
        \\out.push(mk().charAt(1), mk() + "", mk().valueOf(), String(mk()), mk() == "aébc", `${box()}`);
        \\// has / in
        \\out.push(0 in mk(), 3 in mk(), 4 in mk(), "length" in mk(), "2" in box(), "x" in mk());
        \\out.push(mk().hasOwnProperty(0), mk().hasOwnProperty("3"), mk().hasOwnProperty(4), mk().hasOwnProperty("length"), Object.hasOwn(box(), 1));
        \\out.push(mk().propertyIsEnumerable(0), mk().propertyIsEnumerable("length"), mk().propertyIsEnumerable(9));
        \\out.push(Reflect.has(mk(), 1), Reflect.has(mk(), 7));
        \\// descriptors
        \\out.push(J(Object.getOwnPropertyDescriptor(mk(), 0)), J(Object.getOwnPropertyDescriptor(mk(), "length")), J(Object.getOwnPropertyDescriptor(mk(), 4)));
        \\out.push(J(Object.getOwnPropertyDescriptors(new String("ab"))));
        \\out.push(J(Reflect.getOwnPropertyDescriptor(box(), "1")));
        \\// keys
        \\out.push(J(Object.keys(mk())), J(Object.getOwnPropertyNames(mk())), J(Reflect.ownKeys(box())), J(Object.entries(mk())), J(Object.values(mk())));
        \\{ const ks = []; for (const k in mk()) ks.push(k); out.push(J(ks)); }
        \\{ const s = mk(); s.foo = 1; s[9] = 2; s[5] = 3; out.push(J(Object.keys(s)), J(Object.getOwnPropertyNames(s)), s.foo, s[9], s.length); const ks = []; for (const k in s) ks.push(k); out.push(J(ks)); }
        \\// writes (sloppy)
        \\{ const s = mk(); s[0] = "Z"; s.length = 99; out.push(s[0], s.length, J(Object.keys(s))); }
        \\{ const s = mk(); out.push(T(() => { "use strict"; s[1] = "Q"; return "no-throw"; }), s[1]); }
        \\{ const s = mk(); out.push(T(() => { "use strict"; s[10] = "Q"; return s[10]; })); }
        \\{ const s = mk(); out.push(delete s[0], delete s[7], delete s.length, T(() => { "use strict"; return delete s[2]; }), s[0]); }
        \\// defineProperty
        \\{ const s = mk(); out.push(T(() => { Object.defineProperty(s, 0, { value: "a" }); return "ok"; })); }
        \\{ const s = mk(); out.push(T(() => { Object.defineProperty(s, 0, { value: "b" }); return "ok"; })); }
        \\{ const s = mk(); out.push(T(() => { Object.defineProperty(s, 1, { enumerable: false }); return "ok"; })); }
        \\{ const s = mk(); out.push(T(() => { Object.defineProperty(s, 6, { value: 1, configurable: true }); return J(Object.getOwnPropertyNames(s)); })); }
        \\{ const s = mk(); out.push(Reflect.defineProperty(s, 2, { get() { return 1; } }), Reflect.defineProperty(s, 2, { value: "b", writable: false, enumerable: true, configurable: false }), Reflect.set(s, 1, "x"), Reflect.set(s, 8, "x"), s[8], Reflect.deleteProperty(s, 3)); }
        \\// integrity
        \\{ const s = mk(); Object.preventExtensions(s); out.push(s[1], J(Object.keys(s)), Object.isExtensible(s), T(() => { "use strict"; s.q = 1; return "added"; }), 2 in s); }
        \\{ const s = mk(); Object.freeze(s); out.push(Object.isFrozen(s), s[2], J(Object.keys(s))); }
        \\{ const s = mk(); out.push(Object.isFrozen(s), Object.isSealed(s)); Object.seal(s); out.push(Object.isSealed(s), s[3]); }
        \\{ const s = new String(""); out.push(Object.isFrozen(Object.preventExtensions(s)), J(Object.keys(s)), s.length); }
        \\// copies
        \\out.push(J({ ...mk() }), J(Object.assign({}, box())), J(Object.assign([], mk())), J(Array.from(mk())), J([...box()]), J(Array.prototype.slice.call(mk(), 1)), J(Array.prototype.map.call(box(), (c) => c + c)));
        \\out.push(J(Array.prototype.indexOf.call(mk(), "b")), J(Array.prototype.join.call(mk(), "-")), J(Array.prototype.reverse.call(Object("ab") && [..."ab"])), T(() => Array.prototype.reverse.call(mk())));
        \\out.push(J(mk()), J({ a: mk() }), J([box()]));
        \\{ const { 0: a, 1: b, length: l, ...rest } = mk(); out.push(a, b, l, J(rest)); }
        \\{ const [a, , c] = mk(); out.push(a, c); }
        \\// prototype interplay
        \\{ String.prototype[7] = "P"; const s = mk(); out.push(s[7], 7 in s, s.hasOwnProperty(7)); delete String.prototype[7]; }
        \\{ const s = mk(); const o = Object.create(s); out.push(o[1], 1 in o, o.hasOwnProperty(1), o.length, T(() => { "use strict"; o[1] = "w"; return o[1]; })); }
        \\{ const s = mk(); Object.setPrototypeOf(s, null); out.push(s[0], s.length, J(Object.getOwnPropertyNames(s))); }
        \\{ class S extends String { constructor(v) { super(v); this.extra = 1; } } const s = new S("hi"); out.push(s[1], s.extra, J(Object.keys(s)), s.length, s instanceof String); }
        \\// wide / surrogates / long
        \\{ const s = new String("a\u{1F600}b"); out.push(s.length, s[1].charCodeAt(0), s[2].charCodeAt(0), J(Object.keys(s)), s[3]); }
        \\{ const big = "ab".repeat(5000); const s = new String(big); out.push(s[9999], s[10000], Object.keys(s).length, s.length); }
        \\{ const r = "abc" + String(Math.random()).slice(0, 0) + "def"; const s = Object(r + "ghi"); out.push(s[5], s[8], J(Object.keys(s))); }
        \\// sloppy this in String.prototype methods
        \\String.prototype.len2 = function () { return this.length * 2 + (this[0] === "x" ? 1 : 0); };
        \\String.prototype.self = function () { return this; };
        \\out.push("xy".len2(), "ab".len2(), typeof "q".self(), "q".self() instanceof String, "q".self()[0], J(Object.keys("qr".self())));
        \\delete String.prototype.len2; delete String.prototype.self;
        \\// Proxy / Reflect over wrapper
        \\{ const p = new Proxy(mk(), {}); out.push(p[1], 1 in p, J(Reflect.ownKeys(p)), J(Object.getOwnPropertyDescriptor(p, 0))); }
        \\// with + Symbol.iterator + JSON.stringify array-like
        \\out.push(J(Object.fromEntries(Object.entries(new String("ab")))), mk().toString.call(mk()), Object.prototype.toString.call(box()));
        \\// GC survival while lazy
        \\{ const keep = []; for (let i = 0; i < 20000; i++) keep.push(new String("s" + i)); let ok = true; for (let i = 0; i < 20000; i += 997) ok = ok && keep[i][1] === String(i)[0] && Object.keys(keep[i]).length === keep[i].length; out.push(ok); }
        \\print(out.map(String).join("|"));
    ,
        \\a|é|c|undefined|b|undefined|undefined|4|object|z|3|é|aébc|aébc|aébc|true|xyz|true|true|false|true|true|false|true|true|false|true|true|true|false|false|true|false|{"value":"a","writable":false,"enumerable":true,"configurable":false}|{"value":4,"writable":false,"enumerable":false,"configurable":false}|undefined|{"0":{"value":"a","writable":false,"enumerable":true,"configurable":false},"1":{"value":"b","writable":false,"enumerable":true,"configurable":false},"length":{"value":2,"writable":false,"enumerable":false,"configurable":false}}|{"value":"y","writable":false,"enumerable":true,"configurable":false}|["0","1","2","3"]|["0","1","2","3","length"]|["0","1","2","length"]|[["0","a"],["1","é"],["2","b"],["3","c"]]|["a","é","b","c"]|["0","1","2","3"]|["0","1","2","3","5","9","foo"]|["0","1","2","3","5","9","length","foo"]|1|2|4|["0","1","2","3","5","9","foo"]|a|4|["0","1","2","3"]|ERR:TypeError|é|Q|false|true|false|ERR:TypeError|a|ok|ERR:TypeError|ERR:TypeError|["0","1","2","3","6","length"]|false|true|false|true|x|false|é|["0","1","2","3"]|false|ERR:TypeError|true|true|b|["0","1","2","3"]|false|false|true|c|true|[]|0|{"0":"a","1":"é","2":"b","3":"c"}|{"0":"x","1":"y","2":"z"}|["a","é","b","c"]|["a","é","b","c"]|["x","y","z"]|["é","b","c"]|["xx","yy","zz"]|2|"a-é-b-c"|["b","a"]|ERR:TypeError|"aébc"|{"a":"aébc"}|["xyz"]|a|é|4|{"2":"b","3":"c"}|a|b|P|true|false|é|true|false|4|ERR:TypeError|a|4|["0","1","2","3","length"]|i|1|["0","1","extra"]|2|true|4|55357|56832|["0","1","2","3"]|b|b|undefined|10000|10000|f|i|["0","1","2","3","4","5","6","7","8"]|5|4|object|true|q|["0","1"]|é|true|["0","1","2","3","length"]|{"value":"a","writable":false,"enumerable":true,"configurable":false}|{"0":"a","1":"b"}|aébc|[object String]|true
        \\
    );
}

test "yield* steps an intrinsic generator directly and keeps the delegation protocol" {
    // The delegate is stepped without the native call protocol when its
    // `next` is the intrinsic one; an own `next`, re-entrancy, a finished
    // delegate, throw/return forwarding and non-generator iterables all keep
    // their generic behaviour.
    try helpers.expectPrints(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\function* inner() { const a = yield 1; const b = yield a + 1; return a + b; }
        \\function* outer() { const r = yield* inner(); out.push("r=" + r); return r * 2; }
        \\{ const g = outer(); out.push(JSON.stringify(g.next("ignored")), JSON.stringify(g.next(10)), JSON.stringify(g.next(20)), JSON.stringify(g.next())); }
        \\// the inner result object is passed through unchanged
        \\{ let seen; function* raw() { yield 1; } const it = raw(); const origNext = Object.getPrototypeOf(Object.getPrototypeOf(it)).next;
        \\  function* wrap() { yield* it; } const w = wrap(); const r1 = w.next(); out.push(JSON.stringify(r1), Object.keys(r1).join(",")); }
        \\// an own `next` override must be honoured
        \\{ function* base() { yield 1; yield 2; } const it = base(); let calls = 0; it.next = function (v) { calls++; return { value: "own" + calls, done: calls > 2 }; };
        \\  function* d() { return yield* it; } out.push(JSON.stringify([...d()]), calls); }
        \\// re-entrancy: a generator delegating to itself
        \\{ let self; function* loop() { yield* self; } self = loop(); out.push(T(() => self.next())); }
        \\// finished inner
        \\{ function* e() {} function* d() { const v = yield* e(); yield "after:" + v; } out.push(JSON.stringify([...d()])); }
        \\{ function* one() { yield 1; return "ret"; } const it = one(); it.next(); it.next(); function* d() { const v = yield* it; yield "v:" + v; } out.push(JSON.stringify([...d()])); }
        \\// throw / return through the delegate
        \\{ const log = []; function* in2() { try { yield 1; yield 2; } catch (e) { log.push("caught:" + e); yield 99; } finally { log.push("fin"); } }
        \\  function* out2() { yield* in2(); } const g = out2(); g.next(); out.push(JSON.stringify(g.throw("boom")), JSON.stringify(g.return(7)), log.join(",")); }
        \\// errors thrown by the inner body surface from the outer next
        \\{ function* bad() { yield 1; throw new RangeError("x"); } function* d() { yield* bad(); } const g = d(); g.next(); out.push(T(() => g.next()), JSON.stringify(g.next())); }
        \\// deep chain and values
        \\{ function* leaf(n) { for (let i = 0; i < n; i++) yield i; return n; } function* mid(n) { return (yield* leaf(n)) + 1; } function* top(n) { return (yield* mid(n)) + 1; }
        \\  let s = 0; const g = top(1000); let r; while (!(r = g.next()).done) s += r.value; out.push(s, r.value); }
        \\// yield* over non-generator iterables is untouched
        \\{ function* d() { yield* [1, 2]; yield* "ab"; yield* new Set([3]); } out.push(JSON.stringify([...d()])); }
        \\print(out.map(String).join("|"));
    ,
        \\r=30|{"value":1,"done":false}|{"value":11,"done":false}|{"value":60,"done":true}|{"done":true}|{"value":1,"done":false}|value,done|["own1","own2"]|3|ERR:TypeError|["after:undefined"]|["v:undefined"]|{"value":99,"done":false}|{"value":7,"done":true}|caught:boom,fin|ERR:RangeError|{"done":true}|499500|1002|[1,2,"a","b",3]
        \\
    );
}

test "private fields read, write and define through the resident handlers" {
    // Field reads/writes and constructor-time definitions take one shape
    // probe on the hot path; methods, accessors, brands, duplicates and
    // exotic or non-extensible targets keep the checked path. Expected values
    // are a reference engine's, except the three non-extensible cases, where
    // zjs follows the `nonextensible-applies-to-private` rule and throws.
    //
    // Under ZJS_GC_STRESS every safepoint collects, and a 30 000-object live
    // set made this the gc-stress run's slowest test after the young-list one
    // (102 s); a tenth of both loops still churns minors over live instances.
    const stressed = helpers.gcStressed();
    const source = try std.mem.concat(std.testing.allocator, u8, &.{
        if (stressed) "const MANY = 500, KEEP = 3000;\n" else "const MANY = 5000, KEEP = 30000;\n",
        private_fields_source,
    });
    defer std.testing.allocator.free(source);
    const expected_full = private_fields_expected;
    const expected = if (stressed)
        try std.mem.replaceOwned(u8, std.testing.allocator, expected_full, "|225000|", "|22500|")
    else
        try std.testing.allocator.dupe(u8, expected_full);
    defer std.testing.allocator.free(expected);
    try helpers.expectPrints(source, expected);
}

const private_fields_source =
    \\const out = [];
    \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
    \\class A { #x = 1; #y; static #s = 5; #m() { return this.#x * 10; } get #g() { return this.#x + 100; } set #g(v) { this.#x = v; }
    \\  constructor(y) { this.#y = y; }
    \\  static rd(o) { return o.#x; } static wr(o, v) { o.#x = v; return o.#x; } static has(o) { return #x in o; } static y(o) { return o.#y; }
    \\  static m(o) { return o.#m(); } static g(o) { return o.#g; } static sg(o, v) { o.#g = v; return o.#x; } static wm(o) { o.#m = 1; }
    \\  static inc(o) { o.#x++; o.#x += 2; return o.#x; } static s() { return A.#s; } static ws(v) { A.#s = v; return A.#s; } }
    \\const a = new A(7);
    \\out.push(A.rd(a), A.wr(a, 3), A.has(a), A.has({}), A.y(a), A.m(a), A.g(a), A.sg(a, 9), A.inc(a), A.s(), A.ws(6));
    \\out.push(T(() => A.rd({})), T(() => A.wr({}, 1)), T(() => A.rd(1)), T(() => A.wr(null, 1)), T(() => A.has(1)), T(() => A.wm(a)), T(() => A.m({})), T(() => A.g(Object.create(a))));
    \\// frozen / sealed / non-extensible instances: private state is not a property
    \\{ const f = Object.freeze(new A(1)); out.push(A.wr(f, 42), A.inc(f), Object.isFrozen(f), Object.keys(f).length, JSON.stringify(Object.getOwnPropertyNames(f)), Reflect.ownKeys(f).length); }
    \\// return-override: adding the same private name twice / to foreign objects
    \\class Base { constructor(o) { return o; } }
    \\class Stamp extends Base { #id = 1; static id(o) { return o.#id; } static set(o, v) { o.#id = v; } }
    \\{ const o = {}; new Stamp(o); out.push(Stamp.id(o), T(() => new Stamp(o)), Object.keys(o).length); }
    \\{ const o = Object.preventExtensions({}); out.push(T(() => new Stamp(o)), T(() => Stamp.id(o))); }
    \\{ const arr = []; new Stamp(arr); Stamp.set(arr, 5); out.push(Stamp.id(arr), arr.length, JSON.stringify(arr)); }
    \\{ const fn = function () {}; new Stamp(fn); out.push(Stamp.id(fn)); }
    \\{ const p = new Proxy({}, {}); new Stamp(p); out.push(Stamp.id(p), T(() => Stamp.id(new Proxy({}, {})))); }
    \\{ const o = new String("ab"); new Stamp(o); out.push(Stamp.id(o), o[0], JSON.stringify(Object.keys(o))); }
    \\// brands (private methods) on return-override targets
    \\class Branded extends Base { #m() { return "m"; } static call(o) { return o.#m(); } static has(o) { return #m in o; } }
    \\{ const o = {}; new Branded(o); out.push(Branded.call(o), Branded.has(o), Branded.has({}), T(() => new Branded(o)), T(() => new Branded(Object.freeze({})))); }
    \\// many fields, and field order with public ones
    \\class Many { #a = 1; b = 2; #c = 3; d = 4; #e = 5; #f = 6; #g = 7; #h = 8; #i = 9; sum() { return this.#a + this.b + this.#c + this.d + this.#e + this.#f + this.#g + this.#h + this.#i; } }
    \\{ let s = 0; for (let i = 0; i < MANY; i++) s += new Many().sum(); out.push(s, JSON.stringify(Object.keys(new Many()))); }
    \\// initializer that throws leaves earlier fields
    \\class Thrower { #a = 1; #b = (() => { throw new RangeError("x"); })(); }
    \\out.push(T(() => new Thrower()));
    \\// subclass sees its own names only
    \\class Sub extends A { #x = "sub"; static rd2(o) { return o.#x; } }
    \\{ const s = new Sub(2); out.push(A.rd(s), Sub.rd2(s), T(() => Sub.rd2(a))); }
    \\// GC churn keeps private state
    \\{ const keep = []; for (let i = 0; i < KEEP; i++) keep.push(new A(i)); let ok = true; for (let i = 0; i < KEEP; i += 911) ok = ok && A.y(keep[i]) === i && A.rd(keep[i]) === 1; out.push(ok); }
    \\print(out.map(String).join("|"));
;

const private_fields_expected =
    \\1|3|true|false|7|30|103|9|12|5|6|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|42|45|true|0|[]|0|1|ERR:TypeError|0|ERR:TypeError|ERR:TypeError|5|0|[]|1|1|ERR:TypeError|1|a|["0","1"]|m|true|false|ERR:TypeError|ERR:TypeError|225000|["b","d"]|ERR:RangeError|1|sub|ERR:TypeError|true
    \\
;

test "copyWithin and the by-copy array methods move dense elements as blocks" {
    // A fully dense ordinary array is copied, reversed, spliced or shifted
    // as whole element runs; holes, prototype indices, getters, array-likes,
    // proxies and frozen receivers keep the per-index protocol. Mutates
    // Array.prototype, so it runs on its own engine.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const J = (v) => JSON.stringify(v, (k, x) => x === undefined ? "__u" : x);
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const a = [5, 3, 8, 1, 9, 2, 7];
        \\out.push(J(a.toReversed()), J(a.with(2, 0)), J(a.with(-1, "z")), J(a.toSorted()), J(a.toSorted((x, y) => y - x)), J(a.toSpliced(1, 2)), J(a.toSpliced(1, 0, "a", "b")), J(a.toSpliced(-2)), J(a.toSpliced()), J(a.toSpliced(0, 99, 1)), J(a));
        \\out.push(T(() => a.with(7, 1)), T(() => a.with(-8, 1)), J([].toReversed()), J([].toSorted()), J([].toSpliced(0, 0, 1)), T(() => [].with(0, 1)));
        \\// holes read as undefined, results are dense
        \\{ const h = [1, , 3]; const r = h.toReversed(); out.push(J(r), 1 in r, J(h.with(0, 9)), 1 in h.with(0, 9), J(h.toSorted()), J(h.toSpliced(0, 1)), Object.keys(h.toSorted()).length); }
        \\{ const h = [, , 2, undefined, 1]; out.push(J(h.toSorted()), h.toSorted().length, Object.keys(h.toSorted()).join("")); }
        \\// prototype index visible through a hole
        \\{ Array.prototype[1] = "P"; const h = [1, , 3]; out.push(J(h.toReversed()), J(h.with(2, 0)), J(h.toSorted())); delete Array.prototype[1]; }
        \\// array-likes, strings, getters, proxies
        \\out.push(J(Array.prototype.toReversed.call({ length: 3, 0: "a", 2: "c" })), J(Array.prototype.with.call("abc", 1, "X")), J(Array.prototype.toSorted.call("cab")), J(Array.prototype.toSpliced.call({ length: 2, 0: 1, 1: 2 }, 1, 0, 9)));
        \\{ const log = []; const g = [1, 2, 3]; Object.defineProperty(g, 1, { get() { log.push("get1"); return 20; } }); out.push(J(g.toReversed()), J(g.with(0, 0)), J(g.toSorted()), log.length); }
        \\{ const p = new Proxy([3, 1, 2], {}); out.push(J(p.toSorted()), J(p.toReversed()), J(p.with(0, 9)), J(p.toSpliced(1, 1))); }
        \\// subclass results are plain arrays; frozen sources work; results are independent
        \\{ class S extends Array {} const s = S.from([3, 1, 2]); const r = s.toSorted(); out.push(r instanceof S, Array.isArray(r), J(r), s.toReversed().constructor === Array); }
        \\{ const f = Object.freeze([2, 1]); const r = f.toSorted(); r.push(3); out.push(J(r), J(f), Object.isFrozen(r), J(f.toReversed()), J(f.with(0, 5))); }
        \\{ const src = [{ k: 1 }, { k: 2 }]; const r = src.toReversed(); r[0].k = 9; r.length = 1; out.push(J(src), J(r), src.length); }
        \\// comparator that mutates the source and throws
        \\{ const m = [3, 1, 2]; out.push(J(m.toSorted((x, y) => { m.length = 0; return x - y; })), J(m)); }
        \\out.push(T(() => [2, 1].toSorted((x, y) => { throw new RangeError("c"); })), T(() => [1].toSorted(1)));
        \\// copyWithin
        \\{ const c = [1, 2, 3, 4, 5, 6, 7, 8]; out.push(J(c.slice().copyWithin(0, 4)), J(c.slice().copyWithin(2, 0)), J(c.slice().copyWithin(1, 0, 3)), J(c.slice().copyWithin(-2, -4, -3)), J(c.slice().copyWithin(0)), J(c.slice().copyWithin(9, 0)), J(c.slice().copyWithin(3, 1, 6))); }
        \\{ const h = [1, , 3, 4, , 6]; const r = h.copyWithin(0, 3); out.push(J(r), 1 in r, r === h); }
        \\{ Array.prototype[4] = "Q"; const h = [1, 2, 3, 4, , 6]; out.push(J(h.copyWithin(0, 3))); delete Array.prototype[4]; }
        \\{ const f = Object.freeze([1, 2, 3]); out.push(T(() => f.copyWithin(0, 1)), J(f)); const o = { length: 4, 0: "a", 3: "d" }; out.push(J(Array.prototype.copyWithin.call(o, 0, 3)), J(Array.prototype.copyWithin.call({ length: 3, 1: 1 }, 0, 1))); }
        \\{ const big = Array.from({ length: 5000 }, (_, i) => i); big.copyWithin(100, 0, 4000); out.push(big[100], big[4099], big[4100], big[99], big.length); const rs = big.toReversed(); out.push(rs[0], rs.length, big.toSpliced(10, 4980).length, big.with(4999, -1)[4999]); }
        \\{ const s = []; for (let i = 0; i < 3000; i++) s.push([i, i + 1].toReversed(), [i].with(0, { i })); let ok = true; for (let i = 0; i < 3000; i += 97) ok = ok && s[2 * i][0] === i + 1 && s[2 * i + 1][0].i === i; out.push(ok); }
        \\print(out.map(String).join("|"));
    ,
        \\[7,2,9,1,8,3,5]|[5,3,0,1,9,2,7]|[5,3,8,1,9,2,"z"]|[1,2,3,5,7,8,9]|[9,8,7,5,3,2,1]|[5,1,9,2,7]|[5,"a","b",3,8,1,9,2,7]|[5,3,8,1,9]|[5,3,8,1,9,2,7]|[1]|[5,3,8,1,9,2,7]|ERR:RangeError|ERR:RangeError|[]|[]|[1]|ERR:RangeError|[3,"__u",1]|true|[9,"__u",3]|true|[1,3,"__u"]|["__u",3]|3|[1,2,"__u","__u","__u"]|5|01234|[3,"P",1]|[1,"P",0]|[1,3,"P"]|["c","__u","a"]|["a","X","c"]|["a","b","c"]|[1,9,2]|[3,20,1]|[0,20,3]|[1,20,3]|3|[1,2,3]|[2,1,3]|[9,1,2]|[3,2]|false|true|[1,2,3]|true|[1,2,3]|[2,1]|false|[1,2]|[5,1]|[{"k":1},{"k":9}]|[{"k":9}]|2|[1,2,3]|[]|ERR:RangeError|ERR:TypeError|[5,6,7,8,5,6,7,8]|[1,2,1,2,3,4,5,6]|[1,1,2,3,5,6,7,8]|[1,2,3,4,5,6,5,8]|[1,2,3,4,5,6,7,8]|[1,2,3,4,5,6,7,8]|[1,2,3,2,3,4,5,6]|[4,"__u",6,4,"__u",6]|false|true|[4,"Q",6,4,"Q",6]|ERR:TypeError|[1,2,3]|{"0":"d","3":"d","length":4}|{"0":1,"length":3}|0|3999|4100|99|5000|4999|5000|20|-1|true
        \\
    );
}

test "typed array default sort, DataView int offsets and numeric-key rejection match the generic paths" {
    // A comparator-less typed array sort works on the storage in place
    // (numeric order, -0 before +0, NaN last, unaligned views); DataView
    // int32 offsets skip the argument coercion; non-numeric names on a typed
    // array are rejected before the canonical-numeric round trip. Expected
    // values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const S = (ta) => Array.from(ta, (x) => Object.is(x, -0) ? "-0" : String(x)).join(",");
        \\out.push(S(new Float64Array([3, NaN, -0, 0, -Infinity, 1, NaN, Infinity, -2]).sort()));
        \\out.push(S(new Float32Array([0, -0, NaN, 2.5, -1]).sort()), S(new Float16Array ? new Float16Array([3, -0, 0, NaN, 1]).sort() : []));
        \\out.push(S(new Int8Array([127, -128, 0, -1]).sort()), S(new Uint8Array([255, 0, 7]).sort()), S(new Uint8ClampedArray([9, 1]).sort()), S(new Int16Array([-300, 300, 0]).sort()), S(new Uint16Array([65535, 1]).sort()), S(new Int32Array([2147483647, -2147483648, 5]).sort()), S(new Uint32Array([4294967295, 0, 9]).sort()));
        \\out.push(S(new BigInt64Array([5n, -9223372036854775808n, 0n]).sort()), S(new BigUint64Array([18446744073709551615n, 1n]).sort()));
        \\out.push(S(new Int32Array([3, 1, 2]).sort((a, b) => b - a)), S(new Int32Array(0).sort()), S(new Int32Array([1]).sort()));
        \\{ const buf = new ArrayBuffer(16); const u = new Uint8Array(buf); u.set([9, 8, 7, 6, 5, 4, 3, 2, 1]); const v = new Int16Array(buf, 2, 3); v.sort(); out.push(S(u)); const odd = new Uint8Array(buf, 1, 5); odd.sort(); out.push(S(u)); }
        \\{ const f = new Float64Array(new ArrayBuffer(40), 8, 3); f.set([3, -1, 2]); out.push(S(f.sort())); }
        \\{ const r = new ArrayBuffer(8, { maxByteLength: 16 }); const t = new Uint8Array(r); t.set([4, 3, 2, 1]); t.sort(); out.push(S(t)); r.resize(4); out.push(S(t.sort()), t.length); }
        \\{ const a = new Uint8Array(100000); for (let i = 0; i < a.length; i++) a[i] = (i * 7919) & 255; a.sort(); let ok = true; for (let i = 1; i < a.length; i++) ok = ok && a[i - 1] <= a[i]; out.push(ok, a.sort() === a); }
        \\out.push(T(() => Int8Array.prototype.sort.call([1])), T(() => new Int8Array(2).sort(1)));
        \\// DataView fast and generic offsets/values
        \\{ const v = new DataView(new ArrayBuffer(16)); v.setUint32(0, 0xdeadbeef); v.setInt16(4, -2, true); v.setFloat64(8, 1.5); out.push(v.getUint32(0), v.getInt16(4, true), v.getInt16(4), v.getFloat64(8), v.getUint8(0));
        \\  v.setUint8("1", 7); v.setUint8(2.9, "8"); v.setInt8(3, { valueOf() { return -1; } }); out.push(v.getUint8(1), v.getUint8(2), v.getInt8(3), v.getUint8("3"), v.getUint16(1.5));
        \\  out.push(T(() => v.getUint8(-1)), T(() => v.getUint32(13)), T(() => v.setUint32(14, 1)), T(() => v.setUint8(-1, 0)), T(() => v.getUint8(16)), v.getUint8(NaN), T(() => v.setBigInt64(0, 1)), (v.setBigInt64(0, -1n), v.getBigUint64(0)), T(() => DataView.prototype.getUint8.call(new Uint8Array(4), 0)));
        \\  const order = []; v.setUint8({ valueOf() { order.push("i"); return 0; } }, { valueOf() { order.push("v"); return 1; } }); out.push(order.join(""), v.getUint8(0)); }
        \\{ const v = new DataView(new ArrayBuffer(8), 2, 4); v.setUint16(2, 0x1234); out.push(v.getUint16(2), new Uint8Array(v.buffer)[4], T(() => v.getUint32(1))); }
        \\// numeric-looking keys on typed arrays
        \\{ const t = new Uint8Array(4); t["1"] = 5; t["-0"] = 9; t["1.5"] = 3; t["Infinity"] = 2; t["NaN"] = 1; t.foo = 4; t["01"] = 6; t["-1"] = 7;
        \\  out.push(S(t), t["-0"], t["1.5"], t.foo, t["01"], t["-1"], Object.keys(t).join(","), "Infinity" in t, "NaN" in t, "1e3" in t, t.length, t.byteLength); }
        \\// copyWithin / fill / indexOf / subarray / slice / set
        \\{ const t = Int16Array.of(1, 2, 3, 4, 5); out.push(S(t.copyWithin(0, 3)), S(t.fill(9, 1, 3)), t.indexOf(9), t.lastIndexOf(9), S(t.subarray(1, 3)), S(t.slice(-2)), (t.set([7, 7], 3), S(t))); }
        \\print(out.map(String).join("|"));
    ,
        \\-Infinity,-2,-0,0,1,3,Infinity,NaN,NaN|-1,-0,0,2.5,NaN|-0,0,1,3,NaN|-128,-1,0,127|0,7,255|1,9|-300,0,300|1,65535|-2147483648,5,2147483647|0,9,4294967295|-9223372036854775808,0,5|1,18446744073709551615|3,2,1||1|9,8,3,2,5,4,7,6,1,0,0,0,0,0,0,0|9,2,3,4,5,8,7,6,1,0,0,0,0,0,0,0|-1,2,3|0,0,0,0,1,2,3,4|0,0,0,0|4|true|true|ERR:TypeError|ERR:TypeError|3735928559|-2|-257|1.5|222|7|8|-1|255|1800|ERR:RangeError|ERR:RangeError|ERR:RangeError|ERR:RangeError|ERR:RangeError|222|ERR:TypeError|18446744073709551615|ERR:TypeError|iv|1|4660|18|ERR:RangeError|0,5,0,0|undefined|undefined|4|6|undefined|0,1,2,3,foo,01|false|false|false|4|4|4,5,3,4,5|4,9,9,4,5|1|2|9,9|4,5|4,9,9,7,7
        \\
    );
}

test "typed array construction reads a pristine dense array of primitives directly" {
    // Iterating such a source and converting its elements run no code, so
    // the elements are written straight into the result. Object elements,
    // holes, a replaced @@iterator or %ArrayIteratorPrototype%.next, and
    // subclass or non-array sources keep IteratorToList. Expected values are
    // a reference engine's. Mutates built-in prototypes: own engine.
    // Under ZJS_GC_STRESS a 2 000-element source takes the same direct path (29 s at full size).
    try helpers.expectPrintsStressScaled(true,
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const S = (ta) => Array.from(ta, (x) => Object.is(x, -0) ? "-0" : String(x)).join(",");
        \\out.push(S(new Float64Array([1, "2", true, null, undefined, "x", -0, 1e400])), S(new Int8Array([300, -129, 1.9, "0x10"])), S(new Uint8ClampedArray([300, -5, 1.5, 2.5])));
        \\out.push(T(() => new Int8Array([1, Symbol()])), T(() => new Int8Array([1n])), S(new BigInt64Array([1n, 2n])), T(() => new BigInt64Array([1])), T(() => new BigInt64Array(["5"])));
        \\{ const a = [1, 2, 3]; const r = new Int16Array([{ valueOf() { a[1] = 99; return 7; } }, ...a]); out.push(S(r)); }
        \\{ const a = [1, { valueOf() { a[2] = 50; return 2; } }, 3]; out.push(S(new Int32Array(a)), S(a.map(Number))); }
        \\{ const h = [1, , 3]; out.push(S(new Float32Array(h))); }
        \\{ const saved = Array.prototype[Symbol.iterator]; Array.prototype[Symbol.iterator] = function* () { yield 42; }; out.push(S(new Uint8Array([1, 2]))); Array.prototype[Symbol.iterator] = saved; }
        \\{ const it = Object.getPrototypeOf([][Symbol.iterator]()); const n = it.next; it.next = function () { const r = n.call(this); if (!r.done) r.value *= 2; return r; }; out.push(S(new Uint8Array([1, 2]))); it.next = n; }
        \\{ const a = [5, 6]; a[Symbol.iterator] = function* () { yield 9; }; out.push(S(new Uint8Array(a))); }
        \\{ class A extends Array {} const s = A.of(4, 5); out.push(S(new Uint16Array(s))); }
        \\{ let n = 0; const big = Array.from({ length: 20000 }, (_, i) => String(i)); const t = new Float64Array(big); for (const x of t) n += x; out.push(n, t.length); }
        \\out.push(S(new Uint8Array([])), new Uint8Array([]).length, S(new Float64Array(new Set([3, 1]))), S(new Int8Array("12")), S(new Int8Array({ length: 2, 0: 5 })));
        \\print(out.map(String).join("|"));
    ,
        \\1,2,1,0,NaN,NaN,-0,Infinity|44,127,1,16|255,0,2,2|ERR:TypeError|ERR:TypeError|1,2|ERR:TypeError|5|7,1,2,3|1,2,3|1,2,50|1,NaN,3|42|4,8|9|4,5|199990000|20000||0|3,1|0,0,0,0,0,0,0,0,0,0,0,0|5,0
        \\
    , &.{.{ "Array.from({ length: 20000 }", "Array.from({ length: 2000 }" }}, &.{.{ "|199990000|20000|", "|1999000|2000|" }});
}

test "short BigInt division and remainder match the general path" {
    // Truncating quotient, dividend-signed remainder, zero divisors, the
    // minimum value divided by -1 and operands either side of the short
    // range. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const vals = [0n, 1n, -1n, 7n, -7n, 3n, -3n, 2n ** 62n, -(2n ** 62n), 2n ** 63n - 1n, -(2n ** 63n), 2n ** 64n, 123456789012345678n];
        \\const r = [];
        \\for (const a of vals) for (const b of vals) { r.push(T(() => String(a / b)), T(() => String(a % b))); }
        \\out.push(r.join(","));
        \\let n = 0n; for (let i = 0n; i < 2000n; i++) n += i * 3n % 7n - i / 5n; out.push(n);
        \\print(out.join("|"));
    ,
        \\ERR:RangeError,ERR:RangeError,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,ERR:RangeError,ERR:RangeError,1,0,-1,0,0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1,ERR:RangeError,ERR:RangeError,-1,0,1,0,0,-1,0,-1,0,-1,0,-1,0,-1,0,-1,0,-1,0,-1,0,-1,0,-1,ERR:RangeError,ERR:RangeError,7,0,-7,0,1,0,-1,0,2,1,-2,1,0,7,0,7,0,7,0,7,0,7,0,7,ERR:RangeError,ERR:RangeError,-7,0,7,0,-1,0,1,0,-2,-1,2,-1,0,-7,0,-7,0,-7,0,-7,0,-7,0,-7,ERR:RangeError,ERR:RangeError,3,0,-3,0,0,3,0,3,1,0,-1,0,0,3,0,3,0,3,0,3,0,3,0,3,ERR:RangeError,ERR:RangeError,-3,0,3,0,0,-3,0,-3,-1,0,1,0,0,-3,0,-3,0,-3,0,-3,0,-3,0,-3,ERR:RangeError,ERR:RangeError,4611686018427387904,0,-4611686018427387904,0,658812288346769700,4,-658812288346769700,4,1537228672809129301,1,-1537228672809129301,1,1,0,-1,0,0,4611686018427387904,0,4611686018427387904,0,4611686018427387904,37,43784824970597818,ERR:RangeError,ERR:RangeError,-4611686018427387904,0,4611686018427387904,0,-658812288346769700,-4,658812288346769700,-4,-1537228672809129301,-1,1537228672809129301,-1,-1,0,1,0,0,-4611686018427387904,0,-4611686018427387904,0,-4611686018427387904,-37,-43784824970597818,ERR:RangeError,ERR:RangeError,9223372036854775807,0,-9223372036854775807,0,1317624576693539401,0,-1317624576693539401,0,3074457345618258602,1,-3074457345618258602,1,1,4611686018427387903,-1,4611686018427387903,1,0,0,9223372036854775807,0,9223372036854775807,74,87569649941195635,ERR:RangeError,ERR:RangeError,-9223372036854775808,0,9223372036854775808,0,-1317624576693539401,-1,1317624576693539401,-1,-3074457345618258602,-2,3074457345618258602,-2,-2,0,2,0,-1,-1,1,0,0,-9223372036854775808,-74,-87569649941195636,ERR:RangeError,ERR:RangeError,18446744073709551616,0,-18446744073709551616,0,2635249153387078802,2,-2635249153387078802,2,6148914691236517205,1,-6148914691236517205,1,4,0,-4,0,2,2,-2,0,1,0,149,51682510870045594,ERR:RangeError,ERR:RangeError,123456789012345678,0,-123456789012345678,0,17636684144620811,1,-17636684144620811,1,41152263004115226,0,-41152263004115226,0,0,123456789012345678,0,123456789012345678,0,123456789012345678,0,123456789012345678,0,123456789012345678,1,0|-392999
        \\
    );
}

test "Map and Set construction from a pristine dense array skips the iterator" {
    // Builtin adder, untouched array iteration, and (for Map) dense entry
    // pairs fill the collection directly; anything that could run code or
    // throw -- a replaced adder or next, holes, getters, proxies, weak
    // collections, non-entry values -- keeps the iterator protocol and its
    // IteratorClose. Expected values are a reference engine's. Mutates
    // built-in prototypes: own engine.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const D = (c) => JSON.stringify([...c]);
        \\out.push(D(new Set([1, 2, 2, NaN, NaN, -0, 0, "1", undefined])), Object.is([...new Set([-0])][0], 0), D(new Map([[1, "a"], [1, "b"], [-0, "z"], [NaN, 1], [NaN, 2]])), D(new Map([[1, 2, 3]])));
        \\out.push(T(() => new Map([1])), T(() => new Map([[1]])), D(new Map([[1, , 3]].map(x => x))), T(() => new Map([null])), T(() => new Set(5)), T(() => new Map({})), D(new Set()), D(new Map(undefined)), D(new Set(null)));
        \\{ Array.prototype[1] = "P"; out.push(D(new Map([[1]])), D(new Set([1, , 3]))); delete Array.prototype[1]; }
        \\{ const it = Object.getPrototypeOf([][Symbol.iterator]()); const n = it.next; it.next = function () { const r = n.call(this); if (!r.done && typeof r.value === "number") r.value++; return r; }; out.push(D(new Set([1, 2]))); it.next = n; }
        \\{ const a = [1, 2]; a[Symbol.iterator] = function* () { yield 7; }; out.push(D(new Set(a))); }
        \\{ const saved = Set.prototype.add; const log = []; Set.prototype.add = function (v) { log.push(v); return saved.call(this, v * 10); }; out.push(D(new Set([1, 2])), log.join(",")); Set.prototype.add = saved; }
        \\{ const saved = Map.prototype.set; Map.prototype.set = function (k, v) { return saved.call(this, v, k); }; out.push(D(new Map([[1, 2]]))); Map.prototype.set = saved; }
        \\{ class S extends Set { add(v) { return super.add(-v); } } out.push(D(new S([1, 2]))); class M extends Map {} out.push(D(new M([[3, 4]])), new M([[3, 4]]) instanceof M); }
        \\{ const e = [1, 2]; Object.defineProperty(e, 0, { get() { return "g"; } }); out.push(D(new Map([e]))); const p = new Proxy([5, 6], {}); out.push(D(new Map([p]))); }
        \\{ const ret = []; const itp = Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]())); itp.return = function () { ret.push("closed"); return {}; }; out.push(T(() => new Map([[1, 2], 3])), T(() => new WeakSet([1])), T(() => new WeakMap([[1, 2]])), ret.join(",")); delete itp.return; }
        \\{ const k = {}; const ws = new WeakSet([k, k]); const wm = new WeakMap([[k, 1]]); out.push(ws.has(k), wm.get(k)); }
        \\{ const big = Array.from({ length: 30000 }, (_, i) => [i, { i }]); const m = new Map(big); out.push(m.size, m.get(29999).i, new Set(big.map(x => x[0] % 100)).size); }
        \\print(out.map(String).join("|"));
    ,
        \\[1,2,null,0,"1",null]|true|[[1,"b"],[0,"z"],[null,2]]|[[1,2]]|ERR:TypeError|[object Map]|[[1,null]]|ERR:TypeError|ERR:TypeError|ERR:TypeError|[]|[]|[]|[[1,"P"]]|[1,"P",3]|[2,3]|[7]|[10,20]|1,2|[[2,1]]|[-1,-2]|[[3,4]]|true|[["g",2]]|[[5,6]]|ERR:TypeError|ERR:TypeError|ERR:TypeError|closed,closed,closed|true|1|30000|29999|100
        \\
    );
}

test "URI encoders build their ASCII results directly" {
    // encodeURI, encodeURIComponent and escape emit ASCII only; decoding
    // round-trips and the URIError cases are unchanged. Expected values are a
    // reference engine's, printed as escaped JSON.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const inputs = ["", "abc", "a b&c=d/é", "日本語", "\u{1F600}x", "#$&+,/:;=?@-_.!~*'()", "100%", "\u0000\u007f\u0080߿ࠀ￿", 12, null, true];
        \\const out = [];
        \\for (const s of inputs) out.push(T(() => encodeURIComponent(s)), T(() => encodeURI(s)), T(() => escape(s)), T(() => unescape(escape(s))), T(() => decodeURIComponent(encodeURIComponent(s))), T(() => decodeURI(encodeURI(s))));
        \\out.push(T(() => encodeURIComponent("\ud800")), T(() => encodeURI("a\udc00")), T(() => decodeURIComponent("%E0%A4%A")), T(() => decodeURI("%2F%3F")), unescape("%u0041%41%zz"), escape("@*_+-./"));
        \\print(JSON.stringify(out).replace(/[\u007f-\uffff]/g, (c) => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0")));
    ,
        \\["","","","","","","abc","abc","abc","abc","abc","abc","a%20b%26c%3Dd%2F%C3%A9","a%20b&c=d/%C3%A9","a%20b%26c%3Dd/%E9","a b&c=d/\u00e9","a b&c=d/\u00e9","a b&c=d/\u00e9","%E6%97%A5%E6%9C%AC%E8%AA%9E","%E6%97%A5%E6%9C%AC%E8%AA%9E","%u65E5%u672C%u8A9E","\u65e5\u672c\u8a9e","\u65e5\u672c\u8a9e","\u65e5\u672c\u8a9e","%F0%9F%98%80x","%F0%9F%98%80x","%uD83D%uDE00x","\ud83d\ude00x","\ud83d\ude00x","\ud83d\ude00x","%23%24%26%2B%2C%2F%3A%3B%3D%3F%40-_.!~*'()","#$&+,/:;=?@-_.!~*'()","%23%24%26+%2C/%3A%3B%3D%3F@-_.%21%7E*%27%28%29","#$&+,/:;=?@-_.!~*'()","#$&+,/:;=?@-_.!~*'()","#$&+,/:;=?@-_.!~*'()","100%25","100%25","100%25","100%","100%","100%","%00%7F%C2%80%DF%BF%E0%A0%80%EF%BF%BF","%00%7F%C2%80%DF%BF%E0%A0%80%EF%BF%BF","%00%7F%80%u07FF%u0800%uFFFF","\u0000\u007f\u0080\u07ff\u0800\uffff","\u0000\u007f\u0080\u07ff\u0800\uffff","\u0000\u007f\u0080\u07ff\u0800\uffff","12","12","12","12","12","12","null","null","null","null","null","null","true","true","true","true","true","true","ERR:URIError","ERR:URIError","ERR:URIError","%2F%3F","AA%zz","@*_+-./"]
        \\
    );
}

test "IteratorClose resumes an intrinsic generator return without building its result" {
    // finally blocks that yield, throw or return, yield* delegates with a
    // non-object return result, a replaced or removed `return`, destructuring
    // closes and re-entrant closes. Expected values are a reference engine's.
    // Replaces a built-in prototype method: own engine.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const log = [];
        \\function* a() { try { yield 1; yield 2; } finally { log.push("fin-a"); } }
        \\for (const v of a()) { log.push(v); break; }
        \\function* b() { try { yield 1; } finally { log.push("fin-b"); yield "in-finally"; log.push("after"); } }
        \\{ const it = b(); for (const v of it) { break; } log.push(JSON.stringify(it.next()), JSON.stringify(it.next())); }
        \\function* c() { try { yield 1; } finally { throw new RangeError("fin"); } }
        \\out.push(T(() => { for (const v of c()) break; return "no"; }));
        \\function* d() { try { yield 1; } finally { return 5; } }
        \\{ const it = d(); for (const v of it) break; out.push(JSON.stringify(it.next())); }
        \\function* inner() { try { yield "i"; } finally { log.push("fin-inner"); } }
        \\function* outer() { try { yield* inner(); } finally { log.push("fin-outer"); } }
        \\for (const v of outer()) { log.push(v); break; }
        \\{ const bad = { [Symbol.iterator]() { return { next() { return { value: 1, done: false }; }, return() { return 3; } }; } }; function* w() { yield* bad; } out.push(T(() => { for (const v of w()) break; return "no"; })); }
        \\{ let self; function* r() { yield 1; } self = r(); const saved = Object.getPrototypeOf(Object.getPrototypeOf(self)).return; let called = 0; Object.getPrototypeOf(Object.getPrototypeOf(self)).return = function () { called++; return saved.call(this); }; for (const v of r()) break; out.push(called); Object.getPrototypeOf(Object.getPrototypeOf(self)).return = saved; }
        \\{ function* g() { yield 1; } const it = g(); it.return = undefined; for (const v of it) break; out.push(JSON.stringify(it.next())); }
        \\{ function* g() { yield 1; } const it = g(); it.return = () => 7; out.push(T(() => { for (const v of it) break; return "no"; })); }
        \\{ function* g() { yield 1; yield 2; } const [x] = g(); const it = g(); const [y, ...z] = it; out.push(x, y, JSON.stringify(z)); }
        \\{ function* g() { try { yield 1; } finally { log.push("destr"); } } const [x] = g(); out.push(x); }
        \\{ function* g() { for (const v of g2()) { yield v; } } function* g2() { try { yield 1; yield 2; } finally { log.push("nested"); } } for (const v of g()) break; }
        \\{ function* g() { yield 1; } const it = g(); for (const v of it) { out.push(T(() => { for (const w of it) break; return "inner"; })); break; } }
        \\out.push(log.join(","));
        \\print(out.join("|"));
    ,
        \\ERR:RangeError|{"done":true}|ERR:TypeError|1|{"done":true}|ERR:TypeError|1|1|[2]|1|inner|1,fin-a,fin-b,after,{"done":true},{"done":true},i,fin-inner,fin-outer,destr,nested
        \\
    );
}

test "destructuring elisions step built-in iterators without a result object" {
    // Elisions read only `done`: user iterators keep the full protocol, a
    // generator delegating through yield* must not have its delegate's
    // `value` read, and patched next or holes keep the generic step.
    // Expected values are a reference engine's. Mutates built-ins: own engine.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\{ const [a, , b] = [1, 2, 3]; const [, , , c] = [1, 2]; const [, ...r] = [1, 2, 3]; out.push(a, b, c, JSON.stringify(r)); }
        \\{ const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { i++; log.push("n" + i); return { get done() { log.push("d" + i); return i > 3; }, get value() { log.push("v" + i); return i; } }; }, return() { log.push("ret"); return {}; } }; } }; const [x, , y] = it; out.push(x, y, log.join(",")); }
        \\{ const m = new Map([[1, "a"], [2, "b"], [3, "c"]]); const [, [k, v]] = m; const [, s2] = new Set([7, 8]); const [, c2] = "héllo"; out.push(k, v, s2, c2); }
        \\{ const [, , z] = [1, 2, 3].entries(); const [, k2] = [5, 6].keys(); out.push(JSON.stringify(z), k2); }
        \\{ function* g() { yield 1; yield 2; yield 3; } const [, b2] = g(); out.push(b2); }
        \\{ const inner = { [Symbol.iterator]() { return this; }, next() { return { done: false, get value() { out.push("VALUE-READ"); return 0; } }; }, return() { return {}; } }; function* g() { yield* inner; } const [, ] = g(); out.push("gen-elision"); }
        \\{ const a = [1, , 3]; Array.prototype[1] = "P"; const [, h] = a; out.push(h); delete Array.prototype[1]; }
        \\{ const it = [1, 2][Symbol.iterator](); const n = Object.getPrototypeOf(it).next; Object.getPrototypeOf(it).next = function () { out.push("patched"); return n.call(this); }; const [, q] = [1, 2]; out.push(q); Object.getPrototypeOf(it).next = n; }
        \\out.push(T(() => { const [, x] = { [Symbol.iterator]() { return { next() { return 1; } }; } }; }));
        \\print(out.join("|"));
    ,
        \\1|3||[2,3]|1|3|n1,d1,v1,n2,d2,n3,d3,v3,ret|2|b|8|é|[2,3]|1|2|gen-elision|P|patched|patched|2|ERR:TypeError
        \\
    );
}

test "computed object literal keys append to a plain literal directly" {
    // Fresh and duplicate keys, symbols, index-form and near-index strings,
    // __proto__ as a computed key, inherited read-only or setter properties
    // (CreateDataProperty ignores both), GC churn of fresh key atoms, and a
    // throwing key conversion. Expected values are a reference engine's.
    // Mutates Object.prototype: own engine.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const s = Symbol("s"); let i = 0;
        \\const o = { a: 1, [`a`]: 2, ["b" + 1]: 3, [s]: 4, [5]: 5, ["6"]: 6, ["4294967295"]: 7, ["4294967294"]: 8, ["__proto__"]: 9, [{ toString() { return "ts"; } }]: 10, b1: 11, [-0]: 12, [1.5]: 13 };
        \\out.push(JSON.stringify(Object.keys(o)), o.a, o.b1, o[s], o[5], Object.getPrototypeOf(o) === Object.prototype, o.__proto__ === 9, Object.getOwnPropertyNames(o).length, JSON.stringify(Object.getOwnPropertyDescriptor(o, "6")));
        \\{ Object.defineProperty(Object.prototype, "ro", { value: 1, writable: false, configurable: true }); const p = { ["ro"]: 2 }; out.push(p.ro, Object.hasOwn(p, "ro")); delete Object.prototype.ro; }
        \\{ Object.defineProperty(Object.prototype, "st", { set(v) { out.push("SETTER"); }, configurable: true }); const p = { ["st"]: 2 }; out.push(p.st); delete Object.prototype.st; }
        \\{ const keep = []; for (let j = 0; j < 20000; j++) keep.push({ ["k" + j]: j, ["k" + (j + 1)]: j + 1 }); let ok = true; for (let j = 0; j < 20000; j += 777) ok = ok && keep[j]["k" + j] === j && Object.keys(keep[j]).join() === "k" + j + ",k" + (j + 1); out.push(ok); }
        \\{ const c = class { static ["x" + 1] = 1; ["y"] = 2; }; out.push(c.x1, new c().y); }
        \\{ const arr = [1, 2]; const o2 = { [arr]: 1 }; out.push(Object.keys(o2)[0]); }
        \\out.push(T(() => ({ [Symbol.toPrimitive]: 1, [{ [Symbol.toPrimitive]() { throw new RangeError(); } }]: 2 })));
        \\print(out.join("|"));
    ,
        \\["0","5","6","4294967294","a","b1","4294967295","__proto__","ts","1.5"]|2|11|4|5|true|true|10|{"value":6,"writable":true,"enumerable":true,"configurable":true}|2|true|2|true|1|2|1,2|ERR:RangeError
        \\
    );
}

test "Array join converts nested pristine arrays by joining them directly" {
    // Own or inherited replacements of toString, join or @@toPrimitive, a
    // join getter, subclasses, proxies and deep nesting keep or match the
    // generic ToString. Expected values are a reference engine's. Replaces
    // Array.prototype.join: own engine.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const a = [[1, 2], [3, [4, [5]]], ["a", null, undefined, "b"], [], [[]], 7];
        \\out.push(a.join(";"), String(a), a.join(), [a].join("|"), `${[[1], [2]]}`);
        \\{ const x = [1, 2]; x.toString = () => "X"; out.push([x, 3].join(";")); }
        \\{ const x = [1, 2]; x.join = () => "J"; out.push([x, 3].join(";")); }
        \\{ const x = [1, 2]; x[Symbol.toPrimitive] = () => "P"; out.push([x, 3].join(";")); }
        \\{ const saved = Array.prototype.join; Array.prototype.join = function (s) { return "JJ" + saved.call(this, s === undefined ? "+" : s); }; out.push([[1, 2], 3].join(";")); Array.prototype.join = saved; }
        \\{ const x = [1, 2]; Object.defineProperty(x, "join", { get() { out.push("getter"); return Array.prototype.join; } }); out.push([x].join(";")); }
        \\{ class S extends Array {} out.push([S.of(1, 2), 3].join(";")); }
        \\{ const p = new Proxy([1, 2], {}); out.push([p, 3].join(";")); }
        \\{ const deep = []; let cur = deep; for (let i = 0; i < 50; i++) { const n = [i]; cur.push(n); cur = n; } out.push(deep.join().length); }
        \\{ const v = [[new Date(0).getTime()], { toString() { return "O"; } }, [Symbol.iterator.toString()]]; out.push(v.join(";")); }
        \\print(out.join("|"));
    ,
        \\1,2;3,4,5;a,,,b;;;7|1,2,3,4,5,a,,,b,,,7|1,2,3,4,5,a,,,b,,,7|1,2,3,4,5,a,,,b,,,7|1,2|X;3|J;3|P;3|JJJJ1+2;3|getter|1,2|1,2;3|1,2;3|139|0;O;Symbol(Symbol.iterator)
        \\
    );
}

test "minor collections walk only the unsettled tail of weak collections" {
    // Entries settled by one minor are skipped by the next; in-place value
    // replacement with young objects, deletes that move the last entry into
    // a hole, late appends and dropped keys must all still be honoured.
    //
    // The churn loops only have to run minors between the steps; under
    // ZJS_GC_STRESS every safepoint collects, so a tenth of them (45 s at
    // full size) changes nothing the output reports.
    const stressed = helpers.gcStressed();
    const source = try std.mem.concat(std.testing.allocator, u8, &.{
        if (stressed) "const CHURN = 10;\n" else "const CHURN = 1;\n",
        weak_tail_source,
    });
    defer std.testing.allocator.free(source);
    try helpers.expectPrintsFresh(source, weak_tail_expected);
}

const weak_tail_source =
    \\const out = [];
    \\const keys = []; const wm = new WeakMap(); const ws = new WeakSet();
    \\for (let i = 0; i < 2000; i++) { const k = { i }; keys.push(k); wm.set(k, { v: i }); ws.add(k); }
    \\let garbage = []; for (let r = 0; r < 200 / CHURN; r++) garbage.push(new Array(1000).fill(r)); garbage = null;
    \\// In-place value replacement with fresh objects across many minors.
    \\for (let round = 0; round < 30; round++) {
    \\  for (let i = 0; i < keys.length; i += 7) wm.set(keys[i], { v: i * 1000 + round, pad: new Array(8).fill(round) });
    \\  for (let j = 0; j < 400 / CHURN; j++) [{ j }, [j, j], "s" + j];
    \\}
    \\let ok = true;
    \\for (let i = 0; i < keys.length; i++) { const e = wm.get(keys[i]); ok = ok && e !== undefined && (i % 7 === 0 ? e.v === i * 1000 + 29 && e.pad[3] === 29 : e.v === i) && ws.has(keys[i]); }
    \\out.push(ok);
    \\// Deletes that move the last entry into the hole, then more churn.
    \\for (let i = 0; i < keys.length; i += 3) { wm.delete(keys[i]); ws.delete(keys[i]); }
    \\for (let i = 0; i < 300; i++) { const k = { late: i }; keys.push(k); wm.set(k, { v: -i }); }
    \\for (let j = 0; j < 5000 / CHURN; j++) [{ j }, [j]];
    \\ok = true;
    \\for (let i = 0; i < keys.length; i++) { const k = keys[i]; const e = wm.get(k); if (k.late !== undefined) ok = ok && e.v === -k.late; else if (i % 3 === 0) ok = ok && e === undefined && !ws.has(k); else ok = ok && e !== undefined && ws.has(k); }
    \\out.push(ok);
    \\// Dropped keys: their entries must eventually go and the map keep working.
    \\let tmp = []; for (let i = 0; i < 3000 / CHURN; i++) { const k = {}; tmp.push(k); wm.set(k, [i]); }
    \\tmp = null;
    \\for (let j = 0; j < 20000 / CHURN; j++) [{ j }, [j, j, j]];
    \\const survivor = {}; wm.set(survivor, "s"); for (let j = 0; j < 20000 / CHURN; j++) [{ j }];
    \\out.push(wm.get(survivor), wm.has({}), keys.filter((k) => wm.has(k)).length);
    \\print(out.join("|"));
;

const weak_tail_expected =
    \\true|true|s|false|1633
    \\
;

test "OrdinaryToPrimitive of arrays and plain objects skips intrinsic method calls" {
    // String and default hints over arrays and plain objects, with own and
    // inherited valueOf/toString/@@toStringTag replacements, null-prototype
    // objects, proxies, subclasses and other classes. Expected values are a
    // reference engine's. Replaces Object.prototype methods: own engine.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const o = {}, a = [1, [2, 3]], e = [];
        \\out.push(String(o), o + "", `${o}`, String(a), a + "", `${a}`, a + 1, e + "", +e, +[5], [1] == 1, o == "[object Object]", [2] * [3], [] + {}, JSON.stringify([({}) + 1]));
        \\{ const x = { valueOf() { return 42; } }; out.push(x + "", String(x), `${x}`); }
        \\{ const x = { toString() { return "T"; } }; out.push(x + "", String(x)); }
        \\{ const x = [1]; x.valueOf = () => 7; out.push(x + "", String(x), x * 2); }
        \\{ const x = {}; x[Symbol.toStringTag] = "Tag"; out.push(x + "", String(x)); }
        \\{ class K { get [Symbol.toStringTag]() { return "K!"; } } out.push(new K() + ""); }
        \\{ const x = Object.create(null); out.push(T(() => x + ""), T(() => String(x))); }
        \\{ const saved = Object.prototype.valueOf; Object.prototype.valueOf = function () { return "V"; }; out.push({} + "", [1] + "", String({}), String([1])); Object.prototype.valueOf = saved; }
        \\{ const saved = Object.prototype.toString; Object.prototype.toString = function () { return "S"; }; out.push({} + "", String({}), [1] + ""); Object.prototype.toString = saved; }
        \\{ Object.defineProperty(Object.prototype, Symbol.toStringTag, { get() { return "G"; }, configurable: true }); out.push({} + ""); delete Object.prototype[Symbol.toStringTag]; }
        \\{ const p = new Proxy({}, {}); out.push(p + "", String(new Proxy([1, 2], {}))); }
        \\{ out.push(new Date(0) + "" === String(new Date(0)), (function () {}) + "", /x/g + "", new Error("m") + "", new Map() + "", Object(1) + 1, Object("s") + "", Object(Symbol.iterator).toString()); }
        \\{ class A extends Array {} out.push(A.of(1, 2) + "", String(A.of(3))); }
        \\print(out.map(String).join("|"));
    ,
        \\[object Object]|[object Object]|[object Object]|1,2,3|1,2,3|1,2,3|1,2,31||0|5|true|true|6|[object Object]|["[object Object]1"]|42|[object Object]|[object Object]|T|T|7|1|14|[object Tag]|[object Tag]|[object K!]|ERR:TypeError|ERR:TypeError|V|V|[object Object]|1|S|S|1|[object G]|[object Object]|1,2|true|function () {}|/x/g|Error: m|[object Map]|2|s|Symbol(Symbol.iterator)|1,2|3
        \\
    );
}

test "Number predicates and the global isNaN/isFinite take their environment-free bodies" {
    // Every value kind through all six predicates, missing arguments, and
    // the global forms' ToNumber of non-numbers (observable valueOf).
    // Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const vals = [0, -0, 1, -1.5, 2 ** 53, 2 ** 53 - 1, -(2 ** 53 - 1), 1e308, Infinity, -Infinity, NaN, "5", "x", "", null, undefined, true, [], [7], {}, 1n, Symbol.iterator, { valueOf() { return 3; } }];
        \\const out = [];
        \\for (const v of vals) out.push([Number.isNaN, Number.isFinite, Number.isInteger, Number.isSafeInteger, isNaN, isFinite].map((f) => T(() => f(v))).join(","));
        \\out.push(Number.isNaN(), isNaN(), isFinite(), Number.isInteger.call(null, 3), Number.isFinite.length, isNaN.name, Reflect.apply(isFinite, undefined, ["1e3"]));
        \\const log = []; isNaN({ valueOf() { log.push("v"); return 1; } }); out.push(log.join(""));
        \\print(out.join("|"));
    ,
        \\false,true,true,true,false,true|false,true,true,true,false,true|false,true,true,true,false,true|false,true,false,false,false,true|false,true,true,false,false,true|false,true,true,true,false,true|false,true,true,true,false,true|false,true,true,false,false,true|false,false,false,false,false,false|false,false,false,false,false,false|true,false,false,false,true,false|false,false,false,false,false,true|false,false,false,false,true,false|false,false,false,false,false,true|false,false,false,false,false,true|false,false,false,false,true,false|false,false,false,false,false,true|false,false,false,false,false,true|false,false,false,false,false,true|false,false,false,false,true,false|false,false,false,false,ERR:TypeError,ERR:TypeError|false,false,false,false,ERR:TypeError,ERR:TypeError|false,false,false,false,false,true|false|true|false|true|1|isNaN|true|v
        \\
    );
}

test "Array.isArray takes its environment-free body and keeps proxy semantics" {
    // Arrays, subclasses, proxies of arrays (nested), revoked proxies (a
    // TypeError), array-likes and primitives. Expected values are a reference
    // engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const r = Proxy.revocable([], {}); r.revoke();
        \\class A extends Array {}
        \\const vals = [[], [1, 2], new A(), new Proxy([], {}), new Proxy(new Proxy([], {}), {}), new Proxy({}, {}), {}, { length: 0 }, "a", 1, null, undefined, Array.prototype, new Uint8Array(2), arguments => 0];
        \\print([...vals.map((v) => Array.isArray(v)), Array.isArray(), T(() => Array.isArray(r.proxy)), Array.isArray.call(null, []), Array.isArray.length].join("|"));
    ,
        \\true|true|true|true|true|false|false|false|false|false|false|false|true|false|false|false|ERR:TypeError|true|1
        \\
    );
}

test "String.prototype methods behave the same through their environment-free body" {
    // Direct calls, call/apply/Reflect.apply, use as a callback, coerced
    // non-string receivers and arguments (in order), thrown errors, and
    // split/slice in a loop (the internal-body route). Expected values are a
    // reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const out = [];
        \\const s = "Hello, World";
        \\out.push(s.indexOf("o"), s.includes("World"), s.startsWith("He"), s.endsWith("ld"), s.lastIndexOf("o"), s.slice(-5), s.substring(7, 2), s.substr(-5, 3), " x ".trim() + "|", s.padStart(14, "*"), "ab".repeat(3), JSON.stringify(s.split(", ")), s.replace("o", "0"), s.replaceAll("l", "L"), "a".localeCompare("b"), s.search(/W/), JSON.stringify(s.match(/l+/g)), "Å".normalize("NFC").length, s.at(-1));
        \\out.push(String.prototype.indexOf.call(12345, 3), String.prototype.includes.call(true, "ru"), String.prototype.slice.apply([1, 2, 3], [1]), Reflect.apply(String.prototype.padEnd, 7, [3, "0"]), ["a b", "c d"].map(Function.prototype.call, String.prototype.toUpperCase).join());
        \\out.push(["x,y", "z"].map((v) => v.split(",").length).join(), [" a ", "b "].map(Function.call, String.prototype.trim).join("|"));
        \\out.push(T(() => String.prototype.includes.call(null, "a")), T(() => String.prototype.startsWith.call(undefined)), T(() => "a".includes(/a/)), T(() => "a".repeat(-1)), T(() => "a".padStart(Symbol())));
        \\const log = []; const o = { toString() { log.push("recv"); return "zz"; } }; String.prototype.indexOf.call(o, { toString() { log.push("arg"); return "z"; } }); out.push(log.join(","));
        \\{ let n = 0; for (let i = 0; i < 20000; i++) n += ("k" + i + ",v").split(",").length + ("abc" + i).slice(1, 3).length; out.push(n); }
        \\{ "use strict"; out.push(T(() => { "use strict"; const t = "abc"; return t.slice(1); })); }
        \\print(out.join("|"));
    ,
        \\4|true|true|true|8|World|llo, |Wor|x||**Hello, World|ababab|["Hello","World"]|Hell0, World|HeLLo, WorLd|-1|7|["ll","l"]|1|d|2|true|,2,3|700|A B,C D|2,1|a|b|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:RangeError|ERR:TypeError|recv,arg|80000|bc
        \\
    );
}

test "Math.imul, Math.clz32 and Math.random take their int32 direct bodies" {
    // int32 and non-int32 arguments, missing arguments, coercion order.
    // Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const vals = [0, 1, -1, 3, 0x7fffffff, -0x80000000, 2 ** 32 + 5, 1.9, -1.9, NaN, Infinity, "7", null, undefined, true, { valueOf() { return 6; } }, 2 ** 31];
        \\const out = [];
        \\for (const a of vals) { out.push(Math.clz32(a)); for (const b of vals) out.push(Math.imul(a, b)); }
        \\out.push(Math.imul(), Math.imul(3), Math.clz32(), typeof Math.random(), Math.random() < 1 && Math.random() >= 0, Math.random.length, Math.imul.length);
        \\let ok = true; for (let i = 0; i < 1000; i++) { const r = Math.random(); ok = ok && r >= 0 && r < 1; } out.push(ok);
        \\const log = []; Math.imul({ valueOf() { log.push("a"); return 2; } }, { valueOf() { log.push("b"); return 3; } }); out.push(log.join(""));
        \\print(out.map((v) => Object.is(v, -0) ? "-0" : String(v)).join(","));
    ,
        \\32,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,31,0,1,-1,3,2147483647,-2147483648,5,1,-1,0,0,7,0,0,1,6,-2147483648,0,0,-1,1,-3,-2147483647,-2147483648,-5,-1,1,0,0,-7,0,0,-1,-6,-2147483648,30,0,3,-3,9,2147483645,-2147483648,15,3,-3,0,0,21,0,0,3,18,-2147483648,1,0,2147483647,-2147483647,2147483645,1,-2147483648,2147483643,2147483647,-2147483647,0,0,2147483641,0,0,2147483647,-6,-2147483648,0,0,-2147483648,-2147483648,-2147483648,-2147483648,0,-2147483648,-2147483648,-2147483648,0,0,-2147483648,0,0,-2147483648,0,0,29,0,5,-5,15,2147483643,-2147483648,25,5,-5,0,0,35,0,0,5,30,-2147483648,31,0,1,-1,3,2147483647,-2147483648,5,1,-1,0,0,7,0,0,1,6,-2147483648,0,0,-1,1,-3,-2147483647,-2147483648,-5,-1,1,0,0,-7,0,0,-1,-6,-2147483648,32,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,32,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,29,0,7,-7,21,2147483641,-2147483648,35,7,-7,0,0,49,0,0,7,42,-2147483648,32,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,32,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,31,0,1,-1,3,2147483647,-2147483648,5,1,-1,0,0,7,0,0,1,6,-2147483648,29,0,6,-6,18,-6,0,30,6,-6,0,0,42,0,0,6,36,0,0,0,-2147483648,-2147483648,-2147483648,-2147483648,0,-2147483648,-2147483648,-2147483648,0,0,-2147483648,0,0,-2147483648,0,0,0,0,32,number,true,0,2,true,ab
        \\
    );
}

test "Array record methods behave the same through their environment-free body" {
    // Direct calls, generic array-like and string receivers, call/apply/
    // Reflect.apply and use as callbacks, TypeErrors, proxy traps in order,
    // frozen receivers in strict code, subclass species. Expected values are
    // a reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const J = JSON.stringify;
        \\const out = [];
        \\const a = [3, 1, 2];
        \\out.push(a.indexOf(2), a.includes(1), a.at(-1), J(a.slice(1)), J(a.concat([4])), a.join("-"), J([...a].reverse()), J(a.map((x) => x * 2)), J(a.filter((x) => x > 1)), a.reduce((s, x) => s + x, 0), a.some((x) => x > 2), a.every((x) => x > 0), a.find((x) => x < 3), a.findIndex((x) => x === 2), J([[1], [2]].flat()), J(Array.from({ length: 2 }, (_, i) => i)), J(Array.of(7, 8)), J([5, 4].sort()), J([1, 2, 3].fill(0, 1)), J([...a.keys()]), J([...a.entries()]));
        \\const like = { length: 3, 0: "x", 1: "y", 2: "z" };
        \\out.push(Array.prototype.indexOf.call(like, "y"), Array.prototype.join.call(like, "+"), J(Array.prototype.map.call("ab", (c) => c + c)), Reflect.apply(Array.prototype.includes, like, ["z"]), J([[1, 2], [3]].map(Function.prototype.call, Array.prototype.at)), J(Array.prototype.slice.apply(like, [1])));
        \\out.push(T(() => Array.prototype.forEach.call(null, () => {})), T(() => [1].map(5)), T(() => [1].reduce((s, x) => s)), T(() => [].reduce((s, x) => s)), T(() => Array.prototype.at.call(undefined, 0)));
        \\{ const log = []; const p = new Proxy([1, 2], { get(t, k, r) { log.push(String(k)); return Reflect.get(t, k, r); } }); Array.prototype.includes.call(p, 2); out.push(log.join(",")); }
        \\{ "use strict"; const fz = Object.freeze([1, 2]); out.push(T(() => fz.fill(0)), T(() => Array.prototype.copyWithin.call(fz, 0, 1))); }
        \\{ let n = 0; for (let i = 0; i < 20000; i++) n += [i, i + 1].indexOf(i + 1) + [i].concat([i]).length + (["a", "b"].includes("b") ? 1 : 0); out.push(n); }
        \\{ class S extends Array {} const s = S.from([1, 2]); out.push(s.map((x) => x) instanceof S, s.filter(Boolean).constructor.name, J(s.slice(0))); }
        \\print(out.join("|"));
    ,
        \\2|true|2|[1,2]|[3,1,2,4]|3-1-2|[2,1,3]|[6,2,4]|[3,2]|6|true|true|1|2|[1,2]|[0,1]|[7,8]|[4,5]|[1,0,0]|[0,1,2]|[[0,3],[1,1],[2,2]]|1|x+y+z|["aa","bb"]|true|[1,null]|["y","z"]|ERR:TypeError|ERR:TypeError|1|ERR:TypeError|ERR:TypeError|length,0,1|ERR:TypeError|ERR:TypeError|80000|true|S|[1,2]
        \\
    );
}

test "Object.defineProperty direct entry preserves descriptor and proxy effects" {
    try helpers.expectPrints(
        \\const define = Object.defineProperty;
        \\const key = Symbol("key");
        \\const events = [];
        \\const target = {};
        \\const proxy = new Proxy(target, {
        \\  defineProperty(t, k, d) {
        \\    events.push(k === key, d.enumerable, d.value);
        \\    return Reflect.defineProperty(t, k, d);
        \\  }
        \\});
        \\const descriptor = Object.create({get enumerable() { events.push("enum"); return true; }});
        \\descriptor.value = 17;
        \\print(Reflect.apply(define, null, [proxy, key, descriptor]) === proxy, target[key], events.join(","));
        \\try { define(new Proxy({}, {defineProperty() { return false; }}), key, {}); }
        \\catch (e) { print(e instanceof TypeError); }
    , "true 17 enum,true,true,17\ntrue\n");
}

test "Object record methods behave the same through their environment-free body" {
    // Statics and prototype methods, primitive receivers and arguments,
    // TypeErrors, Reflect.apply and use as callbacks, proxy trap order.
    // Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const J = JSON.stringify;
        \\const out = [];
        \\const o = { a: 1, b: 2 };
        \\out.push(J(Object.keys(o)), J(Object.values(o)), J(Object.entries(o)), Object.is(NaN, NaN), Object.is(0, -0), Object.hasOwn(o, "a"), Object.getPrototypeOf(o) === Object.prototype, Object.isFrozen(Object.freeze({})), J(Object.assign({}, o, { c: 3 })), J(Object.fromEntries([["x", 1]])), J(Object.getOwnPropertyNames("ab")), Object.isExtensible(o), J(Object.getOwnPropertyDescriptor(o, "a")), J(Object.create(null, { k: { value: 1, enumerable: true } })), J(Object.groupBy([1, 2, 3], (x) => x % 2 ? "o" : "e")));
        \\out.push(o.hasOwnProperty("a"), Object.prototype.isPrototypeOf.call(Object.prototype, o), o.propertyIsEnumerable("b"), o.toString(), String(o.valueOf() === o), Object.prototype.toString.call(null), Object.prototype.toString.call([]), Object.prototype.toLocaleString.call(5));
        \\out.push(T(() => Object.keys(null)), T(() => Object.hasOwn(undefined, "a")), T(() => Object.defineProperty(1, "a", {})), T(() => Object.setPrototypeOf(Object.preventExtensions({}), {})), T(() => Object.prototype.hasOwnProperty.call(null, "a")));
        \\out.push(J(Object.keys("abc")), Object.getPrototypeOf(1) === Number.prototype, Reflect.apply(Object.keys, null, [[5, 6]]).length, J([o, { z: 0 }].map(Object.keys)), J(["a", "b"].map(Object.hasOwn.bind(null, o))));
        \\{ const log = []; const p = new Proxy({ q: 1 }, { ownKeys(t) { log.push("ownKeys"); return Reflect.ownKeys(t); }, getOwnPropertyDescriptor(t, k) { log.push("gopd:" + String(k)); return Reflect.getOwnPropertyDescriptor(t, k); } }); out.push(J(Object.keys(p)), log.join(",")); }
        \\{ let n = 0; for (let i = 0; i < 20000; i++) n += Object.keys({ [i]: 1, x: 2 }).length + (Object.is(i, i) ? 1 : 0); out.push(n); }
        \\print(out.join("|"));
    ,
        \\["a","b"]|[1,2]|[["a",1],["b",2]]|true|false|true|true|true|{"a":1,"b":2,"c":3}|{"x":1}|["0","1","length"]|true|{"value":1,"writable":true,"enumerable":true,"configurable":true}|{"k":1}|{"o":[1,3],"e":[2]}|true|true|true|[object Object]|true|[object Null]|[object Array]|5|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|["0","1","2"]|true|2|[["a","b"],["z"]]|[true,true]|["q"]|ownKeys,gopd:q|60000
        \\
    );
}

test "Reflect statics behave the same through their environment-free body" {
    // Receivers for accessors, new.target, frozen targets, proxy trap order,
    // revoked proxies, TypeErrors and use through Reflect.apply/callbacks.
    // Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const J = JSON.stringify;
        \\const out = [];
        \\const o = { a: 1, get g() { return this === r ? "recv" : "self"; } }; const r = { tag: 1 };
        \\function F(x) { this.x = x; } class C extends F {}
        \\out.push(Reflect.get(o, "a"), Reflect.get(o, "g", r), Reflect.has(o, "a"), Reflect.has(o, "toString"), Reflect.set(o, "b", 2), o.b, Reflect.defineProperty(o, "c", { value: 3 }), J(Reflect.getOwnPropertyDescriptor(o, "c")), Reflect.deleteProperty(o, "b"), J(Reflect.ownKeys(o)), Reflect.getPrototypeOf(o) === Object.prototype, Reflect.isExtensible(o), Reflect.preventExtensions({}), Reflect.setPrototypeOf({}, null), Reflect.apply(Math.max, null, [1, 5, 2]), Reflect.construct(F, [7]).x, Reflect.construct(F, [1], C) instanceof C);
        \\out.push(T(() => Reflect.get(1, "a")), T(() => Reflect.apply(5)), T(() => Reflect.construct(() => {}, [])), T(() => Reflect.ownKeys(null)), T(() => Reflect.defineProperty({}, "x", 1)));
        \\{ "use strict"; const fz = Object.freeze({ k: 1 }); out.push(Reflect.set(fz, "k", 2), Reflect.deleteProperty(fz, "k"), Reflect.defineProperty(fz, "z", { value: 1 })); }
        \\{ const log = []; const p = new Proxy({}, { has(t, k) { log.push("has:" + k); return true; }, get(t, k, rr) { log.push("get:" + String(k)); return 9; } }); out.push(Reflect.has(p, "q"), Reflect.get(p, "w"), log.join(",")); }
        \\out.push(J([["a"], ["b"]].map((k) => Reflect.has({ a: 1 }, k[0]))), Reflect.apply(Reflect.get, null, [{ z: 4 }, "z"]));
        \\{ const pr = Proxy.revocable({}, {}); pr.revoke(); out.push(T(() => Reflect.get(pr.proxy, "a"))); }
        \\{ let n = 0; for (let i = 0; i < 20000; i++) n += Reflect.get({ v: i }, "v") === i && Reflect.has({ v: 1 }, "v") ? 1 : 0; out.push(n); }
        \\print(out.join("|"));
    ,
        \\1|recv|true|true|true|2|true|{"value":3,"writable":false,"enumerable":false,"configurable":false}|true|["a","g","c"]|true|true|true|true|5|7|true|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|ERR:TypeError|false|false|false|true|9|has:q,get:w|[true,false]|4|ERR:TypeError|20000
        \\
    );
}

test "generators without a parameter prologue park at creation without running the interpreter" {
    // Arguments and rest/default parameters (which do have a prologue), this
    // binding in sloppy and strict generators, captures, return/throw before
    // the first next, class and object generator methods, GC churn.
    // Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const J = JSON.stringify;
        \\const out = [];
        \\function* a(x, y) { yield x + y; yield arguments.length; return [...arguments].join(); }
        \\const ia = a(1, 2, 3); out.push(J(ia.next()), J(ia.next()), J(ia.next()), J(ia.next()));
        \\function* b() { yield this === undefined ? "u" : typeof this; } out.push(J(b().next()), J(b.call(5).next()));
        \\function* c() { "use strict"; yield this; } out.push(J(c.call(7).next()));
        \\let cap = 1; function* d() { yield cap; cap++; yield cap; } const id = d(); cap = 10; out.push(J([...id]), cap);
        \\function* e() { yield 1; } const ie = e(); out.push(J(ie.return(9)), J(ie.next()));
        \\const it2 = e(); out.push(T(() => it2.throw(new RangeError())), J(it2.next()));
        \\function* f(...r) { yield r.length; } out.push(J(f(1, 2, 3).next()));
        \\function* g(p = 5) { yield p; } out.push(J(g().next()), J(g(2).next()));
        \\class K { *m() { yield this.v; } constructor() { this.v = 3; } static *s() { yield "s"; } } out.push(J(new K().m().next()), J(K.s().next()));
        \\const obj = { *gen() { yield super.toString === Object.prototype.toString; } }; out.push(J(obj.gen().next()));
        \\function* h() { const inner = () => arguments[0]; yield inner(); } out.push(J(h("A").next()));
        \\{ const keep = []; for (let i = 0; i < 5000; i++) keep.push(a(i, 1)); let ok = true; for (let i = 0; i < 5000; i += 333) ok = ok && keep[i].next().value === i + 1; out.push(ok); }
        \\out.push(Object.getPrototypeOf(e()) === e.prototype, e() instanceof e, typeof e().next, T(() => new e()));
        \\print(out.join("|"));
    ,
        \\{"value":3,"done":false}|{"value":3,"done":false}|{"value":"1,2,3","done":true}|{"done":true}|{"value":"object","done":false}|{"value":"object","done":false}|{"value":7,"done":false}|[10,11]|11|{"value":9,"done":true}|{"done":true}|ERR:RangeError|{"done":true}|{"value":3,"done":false}|{"value":5,"done":false}|{"value":2,"done":false}|{"value":3,"done":false}|{"value":"s","done":false}|{"value":true,"done":false}|{"value":"A","done":false}|true|true|true|function|ERR:TypeError
        \\
    );
}

test "buffer, DataView and TypedArray methods behave the same through their environment-free bodies" {
    // Accessors (including foreign receivers), DataView reads and writes,
    // resizable and transferred (detached) buffers, TypedArray statics and
    // prototype methods, generic receivers rejected. Expected values are a
    // reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const out = [];
        \\const ab = new ArrayBuffer(16, { maxByteLength: 32 }), dv = new DataView(ab, 2, 8), u8 = new Uint8Array(ab, 4), f64 = new Float64Array(2);
        \\out.push(ab.byteLength, ab.maxByteLength, ab.resizable, ab.detached, dv.byteLength, dv.byteOffset, dv.buffer === ab, u8.length, u8.byteOffset, u8.byteLength, u8.buffer === ab, u8[Symbol.toStringTag], Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Uint8Array.prototype), Symbol.toStringTag).get.call(3));
        \\dv.setUint16(0, 0xbeef); dv.setFloat32(2, 1.5, true); out.push(dv.getUint16(0), dv.getFloat32(2, true), dv.getUint8(1), u8[0], T(() => dv.getUint32(6)), T(() => DataView.prototype.getUint8.call({}, 0)));
        \\out.push(ab.slice(2, 4).byteLength, ArrayBuffer.isView(dv), ArrayBuffer.isView(u8), ArrayBuffer.isView(ab), (ab.resize(24), ab.byteLength), u8.length, T(() => Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, "byteLength").get.call({})));
        \\f64.set([1.5, 2.5]); out.push(f64.join(), f64.subarray(1).length, f64.slice(0, 1)[0], f64.map((x) => x * 2).join(), f64.indexOf(2.5), f64.includes(1.5), f64.at(-1), f64.reverse().join(), Uint8Array.from([1, 2]).join(), Int8Array.of(-1).join(), T(() => Uint8Array.prototype.join.call([])));
        \\const t2 = ab.transfer(); out.push(ab.detached, ab.byteLength, t2.byteLength, T(() => dv.getUint8(0)), u8.length, T(() => u8.fill(1)));
        \\{ let n = 0; const b = new Uint8Array(64), d = new DataView(new ArrayBuffer(8)); for (let i = 0; i < 20000; i++) { b.set([i & 255], i & 63); d.setUint32(0, i); n += d.getUint32(0) === i ? 1 : 0; n += b.subarray(0, 4).length; } out.push(n); }
        \\print(out.join("|"));
    ,
        \\16|32|true|false|8|2|true|12|4|12|true|Uint8Array||48879|1.5|239|0|ERR:RangeError|ERR:TypeError|2|true|true|false|24|20|ERR:TypeError|1.5,2.5|1|1.5|3,5|1|true|2.5|2.5,1.5|1,2|-1|ERR:TypeError|true|0|24|ERR:TypeError|0|ERR:TypeError|100000
        \\
    );
}

test "two flat Latin-1 strings concatenate by direct copy" {
    // Empty and wide operands, numbers, long and repeatedly grown strings,
    // nested wrapping, GC churn. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\let s = ""; for (let j = 0; j < 30; j++) s += j + ","; out.push(s, s.length);
        \\out.push("a" + "", "" + "b", "x" + "é", "é" + "x", "日" + "本", "a" + "日", ("ab" + "cd").length, ("abc" + 1 + 2), 1 + 2 + "c", "x".repeat(300) + "y" === "x".repeat(300) + "y", ("x".repeat(5000) + "z").length);
        \\let t = "q"; for (let i = 0; i < 2000; i++) t += "w"; out.push(t.length, t[1000], t.slice(-3));
        \\let u = ""; for (let i = 0; i < 100; i++) u = "<" + u + ">"; out.push(u.length, u.slice(0, 3), u.endsWith(">>"));
        \\const parts = []; for (let i = 0; i < 20000; i++) parts.push("k" + i + "v"); out.push(parts[19999], parts.join("").length);
        \\print(out.join("|"));
    ,
        \\0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,|80|a|b|xé|éx|日本|a日|4|abc12|3c|true|5001|2001|w|www|200|<<<|true|k19999v|128890
        \\
    );
}

test "property reads on ordinary functions take the ordinary chain lookup" {
    // Static fields, accessors and methods (own and inherited through class
    // extends), lazy name/length/prototype, strict-function poison pills,
    // accessors on Function.prototype. Expected values are a reference
    // engine's. Mutates Function.prototype: own engine.
    try helpers.expectPrintsFresh(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const out = [];
        \\class A { static x = 1; static get g() { return this.name + "!"; } static set g(v) { this.y = v; } static m() { return "m"; } }
        \\class B extends A { static z = 2; }
        \\function f(a, b) {} function sloppy() { return [typeof sloppy.arguments, sloppy.caller === null || typeof sloppy.caller]; }
        \\out.push(A.x, A.g, B.g, B.x, B.z, A.m(), B.m(), A.name, B.length, typeof A.prototype, f.name, f.length, typeof f.prototype, f.prototype.constructor === f, T(() => (function () { "use strict"; }).arguments), T(() => (() => 1).caller), A.toString === Function.prototype.toString, typeof B.call, B.nope, A.hasOwnProperty("g"));
        \\B.g = 5; out.push(B.y, A.y, Object.hasOwn(B, "y"));
        \\f.custom = 3; out.push(f.custom, Object.getOwnPropertyNames(f).filter((k) => k !== "arguments" && k !== "caller").sort().join());
        \\{ Object.defineProperty(Function.prototype, "inh", { get() { return typeof this; }, configurable: true }); out.push(f.inh, A.inh); delete Function.prototype.inh; out.push(f.inh); }
        \\{ let n = 0; for (let i = 0; i < 20000; i++) n += A.x + (B.g === "B!" ? 1 : 0); out.push(n); }
        \\print(out.join("|"));
    ,
        \\1|A!|B!|1|2|m|m|A|0|object|f|2|object|true|ERR:TypeError|ERR:TypeError|true|function||true|5||true|3|custom,length,name,prototype|function|function||40000
        \\
    );
}

test "element writes on Array subclass instances stay dense when they append" {
    // Appends after the [[Set]] prototype walk, gaps, inherited indexed
    // setters / read-only / writable data, non-extensible, frozen and
    // non-writable-length receivers, proxies and holey construction.
    // Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const J = JSON.stringify;
        \\const out = [];
        \\class A extends Array {} class B extends A { constructor(n) { super(n); for (let i = 0; i < n; i++) this[i] = i * 2; this.tag = "b"; } }
        \\const b = new B(5); b[5] = 10; b[7] = 14; out.push(J(b), b.length, 6 in b, b.tag, J(Object.keys(b)), b instanceof A, Array.isArray(b), b.map((x) => x).constructor.name, J(b.slice(1, 3)));
        \\{ class S extends Array {} Object.defineProperty(S.prototype, 0, { set(v) { out.push("setter:" + v); }, configurable: true }); const s = new S(); s[0] = 1; out.push(s.length, 0 in s); }
        \\{ class R extends Array {} Object.defineProperty(R.prototype, 1, { value: "ro", writable: false, configurable: true }); const r = new R(); r[0] = "a"; r[1] = "b"; out.push(J(r), r.length, T(() => { "use strict"; r[1] = "c"; })); }
        \\{ class W extends Array {} W.prototype[2] = "inh"; const w = new W(); w[0] = 0; w[1] = 1; w[2] = 2; out.push(J(w), Object.hasOwn(w, 2), w.length); }
        \\{ class P extends Array {} const p = new P(); Object.preventExtensions(p); out.push(T(() => { "use strict"; p[0] = 1; })); p[0] = 1; out.push(p.length); const f = Object.freeze(new P(1)); out.push(T(() => { "use strict"; f[0] = 1; })); }
        \\{ class L extends Array {} const l = new L(); Object.defineProperty(l, "length", { writable: false }); out.push(T(() => { "use strict"; l[0] = 1; }), l.length); }
        \\{ class Q extends Array {} const q = new Q(); for (let i = 0; i < 1000; i++) q[i] = i; let ok = true; for (let i = 0; i < 1000; i += 37) ok = ok && q[i] === i; q.length = 3; out.push(ok, J(q), q.push(9), q.pop(), J([...q])); }
        \\{ const px = new Proxy(new A(), { set(t, k, v, r) { out.push("trap:" + k); return Reflect.set(t, k, v, r); } }); px[0] = "z"; out.push(px[0]); }
        \\{ class H extends Array {} const h = new H(3); h[0] = "x"; out.push(1 in h, h.length, J(h)); h[3] = "y"; out.push(h.length, J(h)); }
        \\print(out.join("|"));
    ,
        \\[0,2,4,6,8,10,null,14]|8|false|b|["0","1","2","3","4","5","7","tag"]|true|true|B|[2,4]|setter:1|0|true|["a"]|1|ERR:TypeError|[0,1,2]|true|3|ERR:TypeError|0|ERR:TypeError|ERR:TypeError|0|true|[0,1,2]|4|9|[0,1,2]|trap:0|z|false|3|["x",null,null]|4|["x",null,null,"y"]
        \\
    );
}

test "weak collection indexes survive the sweep's compaction" {
    // Collections that drop dead entries relink their index in place, so
    // later lookups, deletes and inserts on a read-mostly WeakMap/WeakSet
    // still find every live key.
    try helpers.expectPrintsFresh(
        \\const wm = new WeakMap(), ws = new WeakSet(), keep = [];
        \\for (let i = 0; i < 300; i++) { const k = { i }; keep.push(k); wm.set(k, i); ws.add(k); }
        \\for (let round = 0; round < 5; round++) { for (let i = 0; i < 400; i++) { wm.set({}, -1); ws.add({}); } for (let g = 0; g < 30000; g++) [{ g }, [g, g]]; }
        \\let ok = true; for (let i = 0; i < 300; i++) ok = ok && wm.get(keep[i]) === i && wm.has(keep[i]) && ws.has(keep[i]);
        \\for (let i = 0; i < 300; i += 3) { wm.delete(keep[i]); ws.delete(keep[i]); }
        \\for (let g = 0; g < 30000; g++) [{ g }];
        \\for (let i = 0; i < 300; i++) ok = ok && (i % 3 === 0 ? !wm.has(keep[i]) && !ws.has(keep[i]) : wm.get(keep[i]) === i && ws.has(keep[i]));
        \\const extra = {}; wm.set(extra, "e"); ok = ok && wm.get(extra) === "e" && !wm.has({});
        \\print(ok);
    ,
        \\true
        \\
    );
}

test "BigInt addition and subtraction of ordinary size skip library allocation" {
    // Every sign/size pairing around the short range, 64-bit limb carries
    // and borrows, multi-thousand-bit operands, and the canonical short form
    // of small results. The output is digested (length and FNV-1a of the
    // joined results); the expected digest is a reference engine's.
    try helpers.expectPrints(
        \\const vals = [0n, 1n, -1n, 2n ** 62n, -(2n ** 62n), 2n ** 63n - 1n, -(2n ** 63n), 2n ** 63n, -(2n ** 63n) - 1n, 2n ** 64n - 1n, 2n ** 64n, -(2n ** 64n), 2n ** 127n + 5n, -(2n ** 200n) + 3n, 2n ** 4095n, -(2n ** 4100n), 123456789012345678901234567890n];
        \\const out = [];
        \\for (const a of vals) for (const b of vals) out.push(String(a + b), String(a - b));
        \\let s = 0n; for (let i = 0n; i < 3000n; i++) s += (1n << 130n) - i; out.push(String(s));
        \\out.push((2n ** 64n - (2n ** 64n - 1n)) === 1n, (-(2n ** 63n)) === (-(2n ** 62n) - 2n ** 62n), typeof ((1n << 80n) - (1n << 80n)));
        \\const text = out.join(",");
        \\let h = 2166136261; for (let i = 0; i < text.length; i++) h = Math.imul(h ^ text.charCodeAt(i), 16777619) >>> 0;
        \\print(text.length + ":" + h);
    ,
        \\168156:1518725431
        \\
    );
}

test "BigInt shifts of ordinary size skip library allocation" {
    // Left and right shifts, negative counts, counts at and past limb
    // boundaries, floor rounding of negative values, huge counts. The output
    // is digested; the expected digest is a reference engine's.
    try helpers.expectPrints(
        \\const T = (f) => { try { return String(f()); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const vals = [0n, 1n, -1n, 3n, -3n, 5n, -8n, 2n ** 63n - 1n, -(2n ** 63n), 2n ** 64n + 7n, -(2n ** 64n) - 1n, (2n ** 200n) + 12345n, -(2n ** 200n) - 1n, -(2n ** 128n), 2n ** 4000n - 1n, -(2n ** 4095n)];
        \\const counts = [0n, 1n, 5n, 63n, 64n, 65n, 127n, 128n, 200n, 4100n, -1n, -5n, -64n, -65n, -300n];
        \\const out = [];
        \\for (const a of vals) for (const c of counts) out.push(T(() => a << c), T(() => a >> c));
        \\out.push(T(() => 1n << (2n ** 40n)), T(() => -1n >> (2n ** 40n)), T(() => 5n >> (2n ** 70n)), T(() => 0n << (2n ** 70n)));
        \\const text = out.join(",");
        \\let h = 2166136261; for (let i = 0; i < text.length; i++) h = Math.imul(h ^ text.charCodeAt(i), 16777619) >>> 0;
        \\print(text.length + ":" + h);
    ,
        \\99815:3017111234
        \\
    );
}

test "BigInt bitwise operators on non-negative values of ordinary size skip library allocation" {
    // and/or/xor over non-negative and negative (general path) operands of
    // several sizes. Digested output; the expected digest is a reference
    // engine's.
    try helpers.expectPrints(
        \\const vals = [0n, 1n, -1n, 7n, -8n, 2n ** 63n - 1n, -(2n ** 63n), 2n ** 64n + 5n, -(2n ** 64n), (2n ** 200n) - 3n, -(2n ** 200n) + 1n, 2n ** 4000n + 12345n, 0xf0f0f0f0f0f0f0f0f0f0n];
        \\const parts = [];
        \\for (const a of vals) for (const b of vals) parts.push(String(a & b), String(a | b), String(a ^ b));
        \\const text = parts.join(",");
        \\let h = 2166136261; for (let i = 0; i < text.length; i++) h = Math.imul(h ^ text.charCodeAt(i), 16777619) >>> 0;
        \\print(text.length + ":" + h + ":" + String((2n ** 65n | 1n) & 3n));
    ,
        \\70009:689356705:1
        \\
    );
}

test "RegExp methods behave the same through their environment-free bodies" {
    // exec/test/match/replace/split/search/matchAll, legacy RegExp statics,
    // foreign receivers, Reflect.apply and callbacks, sticky lastIndex, an
    // own exec override, compile. Expected values are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const T = (f) => { try { return f(); } catch (e) { return "ERR:" + e.constructor.name; } };
        \\const J = JSON.stringify;
        \\const out = [];
        \\const re = /(\d+)-(\w)/g;
        \\out.push(J(re.exec("a 12-x 34-y")), re.lastIndex, re.test("56-z"), re.lastIndex, J("1-a 2-b".match(re)), "1-a 2-b".replace(re, "[$2$1]"), J("a1b2c".split(/\d/)), "abc".search(/c/), J([..."x1y22".matchAll(/\d+/g)].map((m) => m[0])), String(/a/gi), RegExp.prototype.toString.call({ source: "s", flags: "f" }));
        \\/(q)(r)/.exec("pqrs"); out.push(RegExp.$1, RegExp.$2, RegExp.lastMatch, RegExp["$`"], RegExp.input);
        \\out.push(T(() => RegExp.prototype.exec.call({}, "a")), T(() => RegExp.prototype.test.call(1, "a")), Reflect.apply(RegExp.prototype.test, /b/, ["abc"]), J(["a1", "b"].map((s) => /\d/.test(s))), J([/x/].map(Function.prototype.call, RegExp.prototype.toString)));
        \\{ const r = /a/y; r.lastIndex = 1; out.push(r.test("ba"), r.lastIndex, r.test("ba"), r.lastIndex); }
        \\{ const r = /z/; r.exec = () => ({ 0: "hooked", length: 1, index: 0 }); out.push(r.test("q"), J("q".match(r))); }
        \\{ const r = /a/; const c = r.compile("b", "g"); out.push(c === r, r.source, r.flags); }
        \\out.push(RegExp.escape ? typeof RegExp.escape("a.b") : "string");
        \\{ let n = 0; const r = /[a-c]+/y; for (let i = 0; i < 20000; i++) { r.lastIndex = i & 3; if (r.test("abcxabc")) n++; } out.push(n); }
        \\print(out.join("|"));
    ,
        \\["12-x","12","x"]|6|false|0|["1-a","2-b"]|[a1] [b2]|["a","b","c"]|2|["1","22"]|/a/gi|/s/f|q|r|qr|p|pqrs|ERR:TypeError|ERR:TypeError|true|[true,false]|["/x/"]|true|2|false|0|true|{"0":"hooked","length":1,"index":0}|true|b|g|string|15000
        \\
    );
}

test "optional callback call sites in Array.from, TypedArray.from, sort and flatMap" {
    // Each path with and without the callback, a throwing mapper that
    // must close the iterator, and a throwing comparator. Expected values
    // are a reference engine's.
    try helpers.expectPrints(
        \\const out=[];
        \\out.push(Array.from([3,1,2]).join());
        \\out.push(Array.from([3,1,2],(v,i)=>v*10+i).join());
        \\out.push(Array.from({length:3,0:'a',1:'b',2:'c'},function(v,i){return v+i+this.k;},{k:'!'}).join());
        \\out.push(Array.from(new Set([4,5]),v=>v+1).join());
        \\let closed=0; const it={[Symbol.iterator](){return{next(){return{done:false,value:1}},return(){closed++;return{}}}}};
        \\try{Array.from(it,()=>{throw new Error('m')});}catch(e){out.push(e.message+closed);}
        \\out.push(Int8Array.from([1,2,3],v=>v*2).join());
        \\out.push(Int8Array.from({length:2,0:7,1:8}).join());
        \\out.push([3,1,2].sort().join());
        \\out.push([3,1,2].sort((a,b)=>b-a).join());
        \\try{[3,1,2].sort(()=>{throw new Error('c')});}catch(e){out.push(e.message);}
        \\out.push([[1],[2,[3]]].flat(2).join());
        \\out.push([1,2].flatMap(v=>[v,v*2]).join());
        \\out.push([5,4,3].toSorted((a,b)=>a-b).join());
        \\out.push(new Float64Array([3,1,2]).sort().join());
        \\print(out.join('|'));
    ,
        \\3,1,2|30,11,22|a0!,b1!,c2!|5,6|m1|2,4,6|7,8|1,2,3|3,2,1|c|1,2,3|1,2,2,4|3,4,5|1,2,3
        \\
    );
}

test "for-of picks its builtin iterator fast path by class and keeps generator semantics" {
    // Array, Map, Set, string and generator iterators; own or overridden
    // next methods take the generic protocol; yield* passthrough, nested
    // chains, a throwing body, break running finally, re-entry, manual
    // next/return/throw and destructuring. Expected values are a
    // reference engine's.
    try helpers.expectPrints(
        \\const out=[];
        \\function* g(n){ for(let i=0;i<n;i++) yield i; return 'r'; }
        \\let a=[]; for(const v of g(4)) a.push(v); out.push(a.join());
        \\a=[]; for(const v of [5,6]) a.push(v); out.push(a.join());
        \\a=[]; for(const [k,v] of new Map([[1,2],[3,4]])) a.push(k+v); out.push(a.join());
        \\a=[]; for(const v of new Set([7,8])) a.push(v); out.push(a.join());
        \\a=[]; for(const v of 'xy') a.push(v); out.push(a.join());
        \\// own next on a generator instance takes the generic protocol
        \\const go=g(3); go.next=function(){ return {value:'own',done:a.length>=2}; };
        \\a=[]; for(const v of go) a.push(v); out.push(a.join());
        \\// overridden array iterator next
        \\const ai=[1,2][Symbol.iterator](); let cnt=0; ai.next=()=>({value:cnt,done:cnt++>1});
        \\a=[]; for(const v of {[Symbol.iterator]:()=>ai}) a.push(v); out.push(a.join());
        \\// yield* passthrough and nested chains
        \\function* outer(){ yield 'a'; const r=yield* g(2); yield r; }
        \\a=[]; for(const v of outer()) a.push(v); out.push(a.join());
        \\function* map(it,f){ for(const v of it) yield f(v); }
        \\a=[]; for(const v of map(map(g(3),x=>x+1),x=>x*10)) a.push(v); out.push(a.join());
        \\// throw inside the generator propagates; generator is closed afterwards
        \\function* bad(){ yield 1; throw new Error('boom'); }
        \\const b=bad(); try{ for(const v of b) a.push(v); }catch(e){ out.push(e.message, JSON.stringify(b.next())); }
        \\// break runs the generator's finally via return()
        \\let fin=0; function* f2(){ try{ yield 1; yield 2; } finally { fin++; } }
        \\for(const v of f2()) break; out.push('fin'+fin);
        \\// running generator re-entry is a TypeError
        \\function* self(){ for(const v of it2) yield v; } const it2=self();
        \\try{ it2.next(); }catch(e){ out.push(e.constructor.name); }
        \\// manual next with values, return, throw
        \\function* echo(){ let x=yield 0; while(true) x=yield x*2; }
        \\const e=echo(); out.push(e.next().value, e.next(3).value, e.next(5).value, JSON.stringify(e.return(9)), JSON.stringify(e.next()));
        \\function* t(){ try{ yield 1; }catch(err){ yield 'caught '+err; } }
        \\const ti=t(); ti.next(); out.push(ti.throw('x').value);
        \\// destructuring from generators
        \\const [p,q,...rest]=g(5); out.push(p,q,rest.join());
        \\print(out.join('|'));
    ,
        \\0,1,2,3|5,6|3,7|7,8|x,y|own,own|0,1|a,0,1,r|10,20,30|boom|{"done":true}|fin1|TypeError|0|6|10|{"value":9,"done":true}|{"done":true}|caught x|0|1|2,3,4
        \\
    );
}

test "source text and line tables outlive the compile arena" {
    // FunctionDefs come from the compile arena; the source text and the
    // line table they hand to FunctionBytecode must not. toString, a
    // Function/eval compile, a for-update detached segment and a stack
    // line read after later compiles and allocation. Expected values are a
    // reference engine's.
    // Under ZJS_GC_STRESS the kept junk set only has to outlive a few collections (56 s at full size).
    try helpers.expectPrintsStressScaled(false,
        \\const out=[];
        \\function outer(a){
        \\  for (let i = 0, j = 10; i < j; i++, j--) { a += i * j; }
        \\  class K { x = 1; #y = 2; static s = 3; m(){ return this.x + this.#y; } }
        \\  return a + new K().m() + K.s;
        \\}
        \\out.push(outer(1));
        \\out.push(outer.toString().length, outer.toString().split('\n')[2].trim());
        \\const made = new Function('a', 'b', 'return a*b + 1;');
        \\out.push(made(3,4), made.toString().replace(/\s+/g,' '));
        \\const ev = eval('(function evf(z){ for (let k=0;k<2;k++) z++; return z; })');
        \\out.push(ev(5), ev.toString());
        \\for (let n = 0; n < 200; n++) new Function('return ' + n)();
        \\let junk = []; for (let n = 0; n < 50000; n++) junk.push({n});
        \\function thrower(){
        \\  throw new Error('t');
        \\}
        \\try { thrower(); } catch (e) { out.push(/thrower/.test(e.stack), (e.stack.match(/:(\d+):\d+/)||[])[1]); }
        \\out.push(outer.toString() === outer.toString(), String(class C { a = 1 }).length);
        \\print(out.join('|'));
    ,
        \\77|186|class K { x = 1; #y = 2; static s = 3; m(){ return this.x + this.#y; } }|13|function anonymous(a,b ) { return a*b + 1; }|7|function evf(z){ for (let k=0;k<2;k++) z++; return z; }|true|16|true|17
        \\
    , &.{.{ "n < 50000; n++) junk.push", "n < 5000; n++) junk.push" }}, &.{});
}

test "generator parameter captures survive collection before publication and after parking" {
    try helpers.expectPrintsFresh(
        \\let read, readLocal;
        \\function* make(value = {n: 17}, save = (read = () => value),
        \\               collect = $262.gc()) {
        \\    const local = yield value;
        \\    readLocal = () => local;
        \\    yield local;
        \\}
        \\let it = make();
        \\$262.gc();
        \\print(it.next().value === read());
        \\$262.gc();
        \\print(it.next({n: 42}).value === readLocal());
        \\it = null;
        \\$262.gc();
        \\print(read().n, readLocal().n);
    ,
        \\true
        \\true
        \\17 42
        \\
    );
}

test "nested generator construction roots stay protected until their shells finish" {
    // Parameter initializers create generators while the outer shell is
    // still an unpublished construction root, so several roots are live at
    // once and finish in reverse order; a throwing initializer abandons
    // its shell. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out=[];
        \\function* inner(x){ yield x; }
        \\function* mid(a = inner(1), b = [...inner(2)], c = (function*(){ yield* a; })()) { yield [...c].concat(b).join(); }
        \\function* outer(p = mid(), q = mid(inner(5))) { yield p.next().value + ';' + q.next().value; }
        \\for (let i = 0; i < 300; i++) { const g = outer(); const v = g.next().value; if (i === 0) out.push(v); }
        \\let threw = 0;
        \\function* bad(a = (() => { throw new Error('init'); })()) { yield a; }
        \\for (let i = 0; i < 50; i++) { try { bad(); } catch (e) { threw++; } }
        \\out.push(threw);
        \\const keep = []; for (let i = 0; i < 2000; i++) keep.push(mid());
        \\out.push(keep.length, keep[1999].next().value);
        \\print(out.join('|'));
    ,
        \\1,2;5,2|50|2000|1,2
        \\
    );
}

test "BigInt multiply and long division across limb boundaries" {
    // Pseudo-random and all-ones operands of 1..47 limbs, negative
    // dividends and divisors that force the add-back step; exact products
    // divided back. One digest of every result; the expected value is a
    // reference engine's.
    try helpers.expectPrints(
        \\let seed = 12345n;
        \\function rnd(bits) { let v = 0n; for (let k = 0n; k < bits; k += 61n) { seed = (seed * 6364136223846793005n + 1442695040888963407n) & ((1n << 64n) - 1n); v = (v << 61n) | (seed >> 3n); } return v & ((1n << bits) - 1n); }
        \\const allOnes = (b) => (1n << b) - 1n;
        \\let h = 0n;
        \\const mix = (v) => { h = (h * 1000003n + (v & allOnes(64n)) + (v >> 1000n)) & allOnes(64n); };
        \\const sizes = [64n, 65n, 127n, 128n, 129n, 255n, 256n, 512n, 1000n, 2048n, 3000n];
        \\for (const sa of sizes) for (const sb of sizes) for (let r = 0; r < 4; r++) {
        \\  let a = rnd(sa) | (1n << (sa - 1n)), b = rnd(sb) | 1n;
        \\  if (r === 1) { a = allOnes(sa); b = allOnes(sb); }
        \\  if (r === 2) { a = -a; }
        \\  if (r === 3) { b = (1n << (sb - 1n)) + 1n; }
        \\  const p = a * b; mix(p); mix(a / b); mix(a % b); mix(p / b - a); mix(p % b);
        \\  mix((p + 1n) % b); mix((a * a) % b);
        \\}
        \\print(h);
    ,
        \\6706714472834091524n
        \\
    );
}

test "minors skip the young-list unmark only while no collector left a young mark" {
    // Young list carriers (BigInts, closure cells, fresh bytecode) holding
    // young objects across interleaved majors and minors. Safety builds
    // assert the skipped walk would have found nothing marked. Expected
    // values are a reference engine's.
    //
    // The counts only have to put carriers on both sides of each major and
    // run several minors over them. Under ZJS_GC_STRESS every safepoint
    // collects (with the verify trace and the audit walk), and the full counts
    // made this the gc-stress run's slowest test (281 s, the batch gate's
    // critical path); a tenth of the carriers and a hundredth of the churn
    // still run hundreds of minors over carriers made before and after majors.
    const stressed = helpers.gcStressed();
    const source = try std.mem.concat(std.testing.allocator, u8, &.{
        if (stressed) "const CHURN = 300, N = 200;\n" else "const CHURN = 30000, N = 2000;\n",
        young_unmark_source,
    });
    defer std.testing.allocator.free(source);
    try helpers.expectPrints(source, if (stressed)
        "53293318691235620834407297843242n 52723520n 18\n"
    else
        "53293318691235620834407297843308n 519568534n 18\n");
}

const young_unmark_source =
    \\const keep = [];
    \\let total = 0n;
    \\for (let round = 0; round < 6; round++) {
    \\  // Young list carriers (BigInts, closure cells, fresh bytecode) made right
    \\  // before and after a major, each holding young objects.
    \\  const pre = []; for (let i = 0; i < N; i++) { let cell = { v: BigInt(i) << 100n }; pre.push(() => cell.v + 1n); }
    \\  if (round % 2 === 0) $262.gc();
    \\  const post = []; for (let i = 0; i < N; i++) { let cell = { v: (BigInt(i) << 90n) + 3n }; post.push(() => cell.v); }
    \\  keep.push(pre[N - 1], post[N - 1], new Function('x', 'return x * ' + round + 'n;'));
    \\  // Churn to run several minors over the survivors.
    \\  let churn = 0n; for (let i = 0; i < CHURN; i++) churn += (BigInt(i) << 70n) % 1000003n;
    \\  total += churn % 97n + pre[7]() + post[7]();
    \\}
    \\let check = 0n; for (const f of keep) check += f(5n) ?? 0n;
    \\print(total, check % 1000000007n, keep.length);
;

test "derived constructors keep this-binding, new.target and return semantics on their fast paths" {
    // Double super(), this before super(), no super(), object / primitive /
    // undefined returns, fields, multi-level chains, Reflect.construct with a
    // foreign newTarget, super() from an arrow, and identity checks on
    // payload-free values. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\class B { constructor(x) { this.x = x; this.nt = new.target.name; } }
        \\class D extends B { constructor(x, y) { super(x); this.y = y; } }
        \\const d = new D(1, 2); out.push(d.x, d.y, d.nt, d instanceof D, d instanceof B);
        \\class Twice extends B { constructor() { super(1); try { super(2); } catch (e) { out.push(e.constructor.name, this.x); } } }
        \\new Twice();
        \\class Early extends B { constructor() { try { this.z = 1; } catch (e) { out.push(e.constructor.name); } super(3); } }
        \\out.push(new Early().x);
        \\class NoSuper extends B { constructor() { } }
        \\try { new NoSuper(); } catch (e) { out.push(e.constructor.name); }
        \\class RetObj extends B { constructor() { return { r: 1 }; } }
        \\out.push(new RetObj().r);
        \\class RetPrim extends B { constructor() { super(4); return 5; } }
        \\try { out.push(new RetPrim().x); } catch (e) { out.push(e.constructor.name); }
        \\class RetUndef extends B { constructor() { super(6); return undefined; } }
        \\out.push(new RetUndef().x);
        \\class F extends B { f = this.x * 10; constructor(x) { super(x); out.push(this.f); } }
        \\new F(7);
        \\class G extends D { constructor() { super(8, 9); } }
        \\const g = new G(); out.push(g.x, g.y, g.nt);
        \\function Other() {}
        \\const r = Reflect.construct(D, [10, 11], Other); out.push(Object.getPrototypeOf(r) === Other.prototype, r.nt);
        \\class Arrow extends B { constructor() { const init = () => super(12); init(); out.push(this.x); } }
        \\new Arrow();
        \\let n = 0; for (let i = 0; i < 2000; i++) n += new G().y + new D(i, 1).x; out.push(n);
        \\out.push(Object.is(null, null), Object.is(undefined, undefined), Object.is(NaN, NaN), Object.is(0, -0), [null].includes(null), [undefined].indexOf(undefined));
        \\print(out.join('|'));
    ,
        \\1|2|D|true|true|ReferenceError|1|ReferenceError|3|ReferenceError|1|TypeError|6|70|8|9|G|true|Other|12|2017000|true|true|true|false|true|0
        \\
    );
}

test "array for-of and destructuring read the intrinsic iterator protocol directly only while it is untouched" {
    // Own or patched Symbol.iterator, a patched %ArrayIteratorPrototype%.next,
    // a `return` added on the iterator prototype or Object.prototype (closing
    // must call it), an accessor Symbol.iterator, subclasses, typed arrays and
    // mutation during iteration. Expected values are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const run = (label, f) => { try { out.push(label + ':' + f()); } catch (e) { out.push(label + '!' + e.constructor.name); } };
        \\run('plain', () => { const [a, b, ...r] = [1, 2, 3, 4]; let s = 0; for (const v of [5, 6]) s += v; return [a, b, r.join(), s].join(); });
        \\run('holes', () => { const [a, b] = [, 2]; return String(a) + b; });
        \\run('ownIter', () => { const arr = [1, 2]; arr[Symbol.iterator] = function* () { yield 9; }; const [x] = arr; return x; });
        \\const ArrayIterProto = Object.getPrototypeOf([][Symbol.iterator]());
        \\run('closeOnProto', () => { let closed = 0; ArrayIterProto.return = function () { closed++; return {}; }; const [x] = [7, 8]; delete ArrayIterProto.return; return x + '/' + closed; });
        \\run('closeOnObject', () => { let closed = 0; Object.prototype.return = function () { closed++; return {}; }; const [x] = [7, 8]; for (const v of [1, 2]) break; delete Object.prototype.return; return x + '/' + closed; });
        \\run('nextPatched', () => { const orig = ArrayIterProto.next; ArrayIterProto.next = function () { const r = orig.call(this); if (!r.done) r.value *= 10; return r; }; const [a, b] = [1, 2]; let s = 0; for (const v of [3]) s += v; ArrayIterProto.next = orig; return a + ',' + b + ',' + s; });
        \\run('protoIterPatched', () => { const orig = Array.prototype[Symbol.iterator]; Array.prototype[Symbol.iterator] = function* () { yield 'p'; }; const [a] = [1]; Array.prototype[Symbol.iterator] = orig; return a; });
        \\run('getterIter', () => { const arr = [1]; let hits = 0; Object.defineProperty(arr, Symbol.iterator, { get() { hits++; return Array.prototype.values; } }); const [a] = arr; return a + '/' + hits; });
        \\class Sub extends Array {}
        \\run('subclass', () => { const s = Sub.from([4, 5]); const [a, b] = s; return a + b; });
        \\run('nonIterable', () => { const [a] = {}; return a; });
        \\run('mutateDuring', () => { const arr = [1, 2, 3]; const seen = []; for (const v of arr) { seen.push(v); if (v === 1) arr.push(4); } return seen.join(); });
        \\run('typed', () => { const [a, b] = new Int8Array([3, 4]); return a + b; });
        \\print(out.join('|'));
    ,
        \\plain:1,2,3,4,11|holes:undefined2|ownIter:9|closeOnProto:7/1|closeOnObject:7/2|nextPatched:10,20,30|protoIterPatched:p|getterIter:1/1|subclass:9|nonIterable!TypeError|mutateDuring:1,2,3,4|typed:7
        \\
    );
}

test "strict and sloppy exact-args methods share the warm receiver frame" {
    // Strict methods keep a primitive receiver unboxed while sloppy ones box
    // it; class methods, throwing methods, arity mismatches, a detached
    // method, Symbol receivers and chained strict calls. Expected values
    // are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\Number.prototype.sm = function (x) { 'use strict'; return typeof this + ':' + (this + x); };
        \\Number.prototype.lm = function (x) { return typeof this + ':' + (this + x); };
        \\String.prototype.sm2 = function (a) { 'use strict'; return this === 'ab' && a; };
        \\let r = []; for (let i = 0; i < 3; i++) { r.push((5).sm(i), (5).lm(i), 'ab'.sm2(i)); } out.push(r.join(','));
        \\class C { constructor(k) { this.k = k; } m(x) { return this.k + x; } t(x) { if (x > 2) throw new Error('t' + x); return x; } }
        \\const c = new C(10); let n = 0; for (let i = 0; i < 1000; i++) n += c.m(i); out.push(n);
        \\try { for (let i = 0; i < 5; i++) c.t(i); } catch (e) { out.push(e.message); }
        \\const o = { m(x, y) { 'use strict'; return [this === o, x, y].join(); } };
        \\out.push(o.m(1), o.m(1, 2), o.m(1, 2, 3));
        \\const f = c.m; try { f(1); } catch (e) { out.push(e.constructor.name); }
        \\const sym = Symbol('s'); Symbol.prototype.sm = function (x) { 'use strict'; return typeof this + x; }; out.push(sym.sm(1));
        \\if (true) { let acc = 0; const p = { get v() { 'use strict'; return 7; }, inc(x) { 'use strict'; acc += x; return this; } }; p.inc(1).inc(2); out.push(acc, p.v); }
        \\print(out.join('|'));
    ,
        \\number:5,object:5,0,number:6,object:6,1,number:7,object:7,2|509500|t3|true,1,|true,1,2|true,1,2|TypeError|symbol1|3|7
        \\
    );
}

test "padStart, padEnd and repeat build flat Latin-1 results in one allocation" {
    // Latin-1 and wide sources and fillers, ropes, empty and default
    // fillers, fillers longer than the gap, coerced arguments, 0/1/many
    // repeats and the length limits. Expected values are a reference
    // engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const show = (s) => s.length + ':' + JSON.stringify(s);
        \\out.push(show('5'.padStart(4, '0')), show('5'.padEnd(4, 'ab')), show('abc'.padStart(8, 'xyz')), show('abc'.padEnd(8, 'xyz')));
        \\out.push(show('abc'.padStart(2, 'x')), show('abc'.padStart(5, '')), show('abc'.padStart(6)), show('ab'.padEnd(5, undefined)));
        \\out.push(show('é'.padStart(4, 'ñ')), show('x'.padStart(4, '€')), show('€'.padEnd(3, 'a')));
        \\const rope = 'ab' + 'cd'.repeat(3); out.push(show(rope.padStart(12, '-')), show('-'.padEnd(5, rope)));
        \\out.push(show('ab'.repeat(0)), show('ab'.repeat(1)), show('ab'.repeat(5)), show('x'.repeat(17)), show('€'.repeat(3)), show(rope.repeat(2)));
        \\out.push(show('abc'.padStart(7.9, 'z')), show('abc'.padStart('6', 12)), show(String(42).padStart(6, 0)));
        \\try { 'ab'.repeat(-1); } catch (e) { out.push(e.constructor.name); }
        \\try { 'ab'.repeat(2 ** 30); } catch (e) { out.push(e.constructor.name); }
        \\try { 'ab'.padStart(2 ** 31, 'x'); } catch (e) { out.push(e.constructor.name); }
        \\let n = 0; for (let i = 0; i < 2000; i++) n += String(i).padStart(8, '0').charCodeAt(3) + 'ab'.repeat(i % 7).length; out.push(n);
        \\print(out.join('|'));
    ,
        \\4:"0005"|4:"5aba"|8:"xyzxyabc"|8:"abcxyzxy"|3:"abc"|3:"abc"|6:"   abc"|5:"ab   "|4:"ñññé"|4:"€€€x"|3:"€aa"|12:"----abcdcdcd"|5:"-abcd"|0:""|2:"ab"|10:"ababababab"|17:"xxxxxxxxxxxxxxxxx"|3:"€€€"|16:"abcdcdcdabcdcdcd"|7:"zzzzabc"|6:"121abc"|6:"000042"|RangeError|RangeError|RangeError|107990
        \\
    );
}

test "functional regexp replace collects every match before the first replacer call" {
    // Captures (matched and unmatched), empty matches with and without the
    // u flag, non-string replacer results, lastIndex for global and sticky
    // regexps as seen from the replacer, legacy statics, a replacer that
    // recompiles the regexp or throws, ropes, wide strings and named groups
    // (generic path). Expected values are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\out.push('hello world foo bar'.replace(/o/g, c => c.toUpperCase()));
        \\out.push('a1b22c333'.replace(/(\d)(\d)?/g, (m, p1, p2, off, s) => `[${m}|${p1}|${p2}|${off}|${s.length}]`));
        \\out.push('aaa'.replace(/a/, () => 'X'), 'aaa'.replace(/x/g, () => 'X'), ''.replace(/^/g, () => '!'));
        \\out.push('abc'.replace(/(?:)/g, (m, off) => off));
        \\out.push('x-y-z'.replace(/-/g, () => ({ toString() { return '+'; } })));
        \\const re = /b/g; re.lastIndex = 5; out.push('abcb'.replace(re, () => re.lastIndex), re.lastIndex);
        \\const st = /a/y; st.lastIndex = 1; out.push('baa'.replace(st, () => st.lastIndex + '!'), st.lastIndex);
        \\const st2 = /z/y; st2.lastIndex = 1; out.push('baa'.replace(st2, () => '?'), st2.lastIndex);
        \\out.push('aXbXc'.replace(/X/g, () => RegExp.lastMatch + RegExp.leftContext.length));
        \\const mut = /o/g; out.push('foo boo'.replace(mut, () => { mut.compile('b', 'g'); return '_'; }));
        \\out.push('😀a😀'.replace(/(?:)/gu, (m, off) => off + ','));
        \\out.push('ééé'.replace(/é/g, (m, off) => off), '€x€'.replace(/€/g, () => 'e'));
        \\let calls = 0; try { 'aaa'.replace(/a/g, () => { if (++calls === 2) throw new Error('stop'); return 'b'; }); } catch (e) { out.push(e.message, calls); }
        \\out.push(('ab' + 'cd'.repeat(3)).replace(/c/g, (m, off) => off));
        \\out.push('k1=v1;k2=v2'.replace(/(\w+)=(\w+)/g, (m, k, v) => v + '=' + k));
        \\out.push('abc'.replace(/(?<x>b)/g, (m, p1, off, s, groups) => groups.x.toUpperCase()));
        \\let n = 0; for (let i = 0; i < 500; i++) n += ('x' + i + 'y').replace(/\d/g, d => d * 2).length; out.push(n);
        \\print(out.join('|'));
    ,
        \\hellO wOrld fOO bar|a[1|1|undefined|1|9]b[22|2|2|3|9]c[33|3|3|6|9][3|3|undefined|8|9]|Xaa|aaa|!|0a1b2c3|x+y+z|a0c0|0|b2!a|2|baa|0|aX3bX3c|f__ b__|0,😀2,a3,😀5,|012|exe|stop|2|ab2d4d6d|v1=k1;v2=k2|aBc|2890
        \\
    );
}

test "cached host time zone offsets agree with the local date fields in any zone" {
    // Instants across six decades visited forward, backward and interleaved
    // so the offset cache grows, resets and is reused; in every host zone
    // the local fields must invert to the instant's offset and round-trip.
    try helpers.expectPrints(
        \\const times = [];
        \\for (let y = 1970; y <= 2030; y += 3) for (let m = 0; m < 12; m++) for (const d of [1, 9, 17, 25]) for (const h of [0, 2, 5, 13, 23]) times.push(Date.UTC(y, m, d, h, 17, 3, 5));
        \\const orders = [times, times.slice().reverse(), times.filter((_, i) => i % 7 === 0).concat(times.filter((_, i) => i % 7 === 3))];
        \\let bad = 0, checked = 0;
        \\for (const order of orders) {
        \\  for (const t of order) {
        \\    const d = new Date(t);
        \\    const local = Date.UTC(d.getFullYear(), d.getMonth(), d.getDate(), d.getHours(), d.getMinutes(), d.getSeconds(), d.getMilliseconds());
        \\    if (local - t !== -d.getTimezoneOffset() * 60000) bad++;
        \\    const back = new Date(d.getFullYear(), d.getMonth(), d.getDate(), d.getHours(), d.getMinutes(), d.getSeconds(), d.getMilliseconds());
        \\    if (new Date(back.getTime()).getHours() !== d.getHours()) bad++;
        \\    checked++;
        \\  }
        \\}
        \\print(checked, bad);
    ,
        \\11520 0
        \\
    );
}

test "error call sites name frames from interned function names" {
    // Plain, non-ASCII, anonymous, redefined and non-string function names,
    // native frames and the top-level frame, as CallSite.getFunctionName
    // reports them.
    try helpers.expectPrintsFresh(
        \\const names = (f) => { Error.prepareStackTrace = (e, sites) => sites.map(s => String(s.getFunctionName()) + (s.isNative() ? '*' : '')).join(','); try { return f(); } finally { Error.prepareStackTrace = undefined; } };
        \\function outer() { return inner(); } function inner() { return new Error('e').stack; }
        \\const named = { ['ünï']() { return new Error('u').stack; } };
        \\const anon = (() => () => new Error('a').stack)();
        \\function renamed() { return new Error('r').stack; } Object.defineProperty(renamed, 'name', { value: 'changedName' });
        \\function nonString() { return new Error('n').stack; } Object.defineProperty(nonString, 'name', { value: 42 });
        \\const out = [names(outer), names(() => named['ünï']()), names(anon), names(renamed), names(nonString), names(() => [1].map(() => new Error('m').stack)[0])];
        \\let n = 0; for (let i = 0; i < 300; i++) n += names(outer).length; out.push(n);
        \\print(out.join('|'));
    ,
        \\inner,outer,names,<eval>|ünï,null,names,<eval>|null,names,<eval>|changedName,names,<eval>|null,names,<eval>|null,map*,null,names,<eval>|7200
        \\
    );
}

test "string-pattern replace splices flat Latin-1 results directly" {
    // First match only, empty and missing patterns, `$` patterns (general
    // path), wide strings, ropes, coerced arguments, callbacks, String
    // wrappers, replaceAll and the unchanged-receiver identity. Expected
    // values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\out.push('the quick brown fox'.replace('quick', 'slow'), 'aaa'.replace('a', 'b'), 'abc'.replace('', '-'), ''.replace('', 'x'), 'abc'.replace('z', 'y'), 'abc'.replace('abc', ''));
        \\out.push('a$b'.replace('$', 'S'), 'x'.replace('x', '$&$&'), 'xyz'.replace('y', "$`|$'"), 'ab'.replace('b', '$$'));
        \\out.push('héllo'.replace('é', 'e'), 'h€llo'.replace('l', 'L'), 'abc'.replace('b', '€'), ('ab' + 'cd'.repeat(3)).replace('dc', '_'));
        \\out.push('abc'.replace('b', 42), 'abc'.replace(98 === 98 ? 'b' : 0, null), 'a1a'.replace(1, 'one'));
        \\out.push('abc'.replace('b', () => 'F'), new String('abc').replace('a', 'A'), 'abab'.replaceAll('a', 'x'));
        \\const s = 'abc'; out.push(s.replace('q', 'r') === s);
        \\let n = 0; for (let i = 0; i < 1000; i++) n += ('k' + i + 'v').replace('k', 'kk').length; out.push(n);
        \\print(out.join('|'));
    ,
        \\the slow brown fox|baa|-abc|x|abc||aSb|xx|xx|zz|a$|hello|h€Llo|a€c|abc_dcd|a42c|anullc|aonea|aFc|Abc|xbxb|true|5890
        \\
    );
}

test "trim scans flat Latin-1 strings by byte" {
    // Every Latin-1 whitespace and line terminator, NEL (not whitespace),
    // wide whitespace (general path), empty and all-space strings, ropes.
    // Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const ws = ['\t', '\n', '\v', '\f', '\r', ' ', ' ', '\u0085', ' ', ' ', '﻿', 'x'];
        \\for (const w of ws) out.push(JSON.stringify((w + 'a' + w).trim()), JSON.stringify((w + 'a' + w).trimStart()), JSON.stringify((w + 'a' + w).trimEnd()));
        \\out.push(JSON.stringify('   '.trim()), JSON.stringify(''.trim()), JSON.stringify(' é '.trim()), JSON.stringify((' a' + ' b '.repeat(2)).trim()));
        \\let n = 0; for (let i = 0; i < 1000; i++) n += (' '.repeat(i % 5) + 'v' + i + '\t'.repeat(i % 3)).trim().length; out.push(n);
        \\print(out.join('|'));
    ,
        \\"a"|"a\t"|"\ta"|"a"|"a\n"|"\na"|"a"|"a\u000b"|"\u000ba"|"a"|"a\f"|"\fa"|"a"|"a\r"|"\ra"|"a"|"a "|" a"|"a"|"a "|" a"|"a"|"a"|"a"|"a"|"a "|" a"|"a"|"a "|" a"|"a"|"a﻿"|"﻿a"|"xax"|"xax"|"xax"|""|""|"é"|"a b  b"|3890
        \\
    );
}

test "a Proxy receiver of a named get enters its trap in the current Machine" {
    // Trap receiver identity and call log, absent/revoked/throwing/
    // inherited/accessor/native traps, nested proxies, the non-configurable
    // invariant, length, a Proxy on an ordinary prototype chain. Expected
    // values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const run = (l, f) => { try { out.push(l + ':' + f()); } catch (e) { out.push(l + '!' + e.constructor.name); } };
        \\const t = { a: 1, b: { c: 2 } };
        \\const log = [];
        \\const p = new Proxy(t, { get(target, key, recv) { log.push(String(key)); return recv === p ? Reflect.get(target, key) : 'recv?'; } });
        \\run('basic', () => [p.a, p.b.c, p.zz, p['a'], p[Symbol.iterator] === undefined].join());
        \\run('log', () => log.join());
        \\run('notrap', () => { const q = new Proxy({ x: 5 }, {}); return q.x + ',' + q.y; });
        \\run('revoked', () => { const r = Proxy.revocable({ x: 1 }, {}); r.revoke(); return r.proxy.x; });
        \\run('throws', () => new Proxy({}, { get() { throw new TypeError('trap'); } }).k);
        \\run('inherited', () => { const h = Object.create({ get(t, k) { return k + '!'; } }); return new Proxy({}, h).hi; });
        \\run('getterTrap', () => { const h = { get get() { return (t, k) => 'g' + k; } }; return new Proxy({}, h).z; });
        \\run('nested', () => new Proxy(new Proxy({ v: 3 }, { get: (t, k) => t[k] * 2 }), {}).v);
        \\run('invariant', () => { const o = {}; Object.defineProperty(o, 'fixed', { value: 1, writable: false, configurable: false }); return new Proxy(o, { get: () => 2 }).fixed; });
        \\run('length', () => new Proxy([1, 2, 3], { get: (t, k) => k === 'length' ? 99 : t[k] }).length);
        \\run('protoChain', () => { const base = new Proxy({}, { get: (t, k) => 'p:' + String(k) }); const o = Object.create(base); o.own = 1; return o.own + ',' + o.missing; });
        \\run('nativeTrap', () => new Proxy({ x: 1 }, { get: Reflect.get }).x);
        \\let s = 0; const hot = new Proxy({ k: 2 }, { get(t, k) { return t[k]; } }); for (let i = 0; i < 2000; i++) s += hot.k; out.push(s);
        \\print(out.join('|'));
    ,
        \\basic:1,2,,1,true|log:a,b,zz,a,Symbol(Symbol.iterator)|notrap:5,undefined|revoked!TypeError|throws!TypeError|inherited:hi!|getterTrap:gz|nested:6|invariant!TypeError|length:99|protoChain:1,p:missing|nativeTrap:1|4000
        \\
    );
}

test "a Proxy put_field enters its set trap in the current Machine" {
    // Trap receiver identity and log, falsish results in sloppy and strict code, the non-writable and setter-less invariants, absent/revoked/throwing/inherited/native traps, nested proxies, the assignment result and class instances. Expected values are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const run = (l, f) => { try { out.push(l + ':' + f()); } catch (e) { out.push(l + '!' + e.constructor.name); } };
        \\const log = [];
        \\const t = { a: 0 };
        \\const p = new Proxy(t, { set(target, key, value, recv) { log.push(String(key) + '=' + value + (recv === p)); target[key] = value * 2; return true; } });
        \\run('basic', () => { p.a = 3; p.b = 4; return t.a + ',' + t.b; });
        \\run('log', () => log.join());
        \\run('falseSloppy', () => { const q = new Proxy({}, { set: () => false }); q.x = 1; return 'ok'; });
        \\run('falseStrict', () => { 'use strict'; const q = new Proxy({}, { set: () => 0 }); q.x = 1; return 'no'; });
        \\run('invariant', () => { const o = {}; Object.defineProperty(o, 'f', { value: 1, writable: false, configurable: false }); const q = new Proxy(o, { set: () => true }); q.f = 2; return 'no'; });
        \\run('invariantSame', () => { const o = {}; Object.defineProperty(o, 'f', { value: 1, writable: false, configurable: false }); const q = new Proxy(o, { set: () => true }); q.f = 1; return 'ok'; });
        \\run('accessorNoSetter', () => { const o = {}; Object.defineProperty(o, 'g', { get() { return 1; }, configurable: false }); const q = new Proxy(o, { set: () => true }); q.g = 2; return 'no'; });
        \\run('notrap', () => { const o = {}; const q = new Proxy(o, {}); q.z = 5; return o.z; });
        \\run('revoked', () => { const r = Proxy.revocable({}, { set: () => true }); r.revoke(); r.proxy.k = 1; return 'no'; });
        \\run('throws', () => { const q = new Proxy({}, { set() { throw new RangeError('s'); } }); q.k = 1; return 'no'; });
        \\run('inherited', () => { const seen = []; const h = Object.create({ set(t, k, v) { seen.push(k + v); return true; } }); const q = new Proxy({}, h); q.m = 7; return seen.join(); });
        \\run('native', () => { const o = {}; const q = new Proxy(o, { set: Reflect.set }); q.n = 9; return o.n; });
        \\run('nested', () => { const o = {}; const q = new Proxy(new Proxy(o, { set(t, k, v) { t[k] = v + 1; return true; } }), {}); q.v = 1; return o.v; });
        \\run('chainResult', () => { const q = new Proxy({}, { set: () => true }); return (q.c = 5); });
        \\run('class', () => { class C { constructor(x) { this.x = x; } } const q = new Proxy(new C(1), { set(t, k, v) { t[k] = -v; return true; } }); q.x = 3; return q.x; });
        \\let s = 0; const hot = new Proxy({ k: 0 }, { set(t, k, v) { t[k] = v; s += v; return true; } }); for (let i = 0; i < 2000; i++) hot.k = i; out.push(s);
        \\print(out.join('|'));
    ,
        \\basic:6,8|log:a=3true,b=4true|falseSloppy:ok|falseStrict!TypeError|invariant!TypeError|invariantSame:ok|accessorNoSetter!TypeError|notrap:5|revoked!TypeError|throws!RangeError|inherited:m7|native:9|nested:2|chainResult:5|class:-3|1999000
        \\
    );
}

test "computed stores with an existing string or symbol key write own data slots directly" {
    // Own and new keys, read-only and frozen targets in sloppy and strict code, own and inherited setters, index-like strings and length, symbols, mapped arguments, TypedArray canonical numeric strings, a key object and the global object. Expected values are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const run = (l, f) => { try { out.push(l + ':' + f()); } catch (e) { out.push(l + '!' + e.constructor.name); } };
        \\run('own', () => { const o = { a: 1 }; const k = 'a'; o[k] = 5; return o.a; });
        \\run('new', () => { const o = {}; const k = 'b' + 1; o[k] = 2; return JSON.stringify(o); });
        \\run('readonly', () => { const o = {}; Object.defineProperty(o, 'r', { value: 1, writable: false }); o['r'] = 2; return o.r; });
        \\run('readonlyStrict', () => { 'use strict'; const o = {}; Object.defineProperty(o, 'r', { value: 1, writable: false }); o['r'] = 2; return o.r; });
        \\run('setter', () => { let got; const o = { set s(v) { got = v; } }; o['s'] = 3; return got; });
        \\run('protoSetter', () => { let got; const o = Object.create({ set s(v) { got = v; } }); o['s'] = 4; return got + ',' + Object.keys(o).length; });
        \\run('indexStr', () => { const a = [1, 2, 3]; a['1'] = 9; a['01'] = 7; return a.join() + ',' + a['01'] + ',' + a.length; });
        \\run('length', () => { const a = [1, 2, 3]; a['length'] = 1; return a.join(); });
        \\run('symbol', () => { const s = Symbol('k'); const o = { [s]: 1 }; o[s] = 2; return o[s]; });
        \\run('mapped', () => { function f(x) { arguments['0'] = 5; return x; } return f(1); });
        \\run('typed', () => { const t = new Int8Array(2); t['-0'] = 5; t['1.5'] = 6; t['1'] = 7; return t.join() + ',' + Object.keys(t).join(); });
        \\run('frozen', () => { 'use strict'; const o = Object.freeze({ f: 1 }); o['f'] = 2; return 'no'; });
        \\run('proxyKey', () => { const o = { p: 1 }; const k = { toString() { return 'p'; } }; o[k] = 8; return o.p; });
        \\run('global', () => { globalThis['__gk'] = 1; globalThis['__gk'] = 2; return globalThis.__gk; });
        \\let n = 0; const o = { x: 0, y: 0 }; const ks = ['x', 'y']; for (let i = 0; i < 2000; i++) { o[ks[i & 1]] = i; n += o.x + o.y; } out.push(n);
        \\print(out.join('|'));
    ,
        \\own:5|new:{"b1":2}|readonly:1|readonlyStrict!TypeError|setter:3|protoSetter:4,0|indexStr:1,9,3,7,3|length:1|symbol:2|mapped:5|typed:0,7,0,1|frozen!TypeError|proxyKey:8|global:2|3996001
        \\
    );
}

test "split of flat Latin-1 strings builds an exactly sized realm array" {
    // Empty source and separator, adjacent and trailing separators,
    // multi-unit separators, limits and coerced/regexp/wide separators
    // (general path), ropes, String wrappers, the result prototype and a
    // grown result. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const show = (a) => a.length + ':' + JSON.stringify(a);
        \\out.push(show('a,b,c'.split(',')), show('abc'.split('')), show(''.split('')), show(''.split(',')), show(',,'.split(',')), show('a::b::'.split('::')), show('abc'.split('abc')), show('abc'.split('abcd')));
        \\out.push(show('a,b'.split(',', 1)), show('a,b'.split(',', undefined)), show('a,b'.split()), show('a1b1c'.split(1)), show('aXbXc'.split(/X/)), show('a€b'.split('€')), show('é,ü'.split(',')));
        \\out.push(show(('ab' + ',cd'.repeat(2)).split(',')), show(new String('x,y').split(',')), Object.getPrototypeOf('a,b'.split(',')) === Array.prototype);
        \\const r = 'q,w'.split(','); r.push('e'); out.push(show(r));
        \\let n = 0; for (let i = 0; i < 1000; i++) n += ('k' + i + ',v' + i).split(',')[1].length; out.push(n);
        \\print(out.join('|'));
    ,
        \\3:["a","b","c"]|3:["a","b","c"]|0:[]|1:[""]|3:["","",""]|3:["a","b",""]|2:["",""]|1:["abc"]|1:["a"]|2:["a","b"]|1:["a,b"]|3:["a","b","c"]|3:["a","b","c"]|2:["a","b"]|2:["é","ü"]|3:["ab","cd","cd"]|2:["x","y"]|true|3:["q","w","e"]|3890
        \\
    );
}

test "JSON.parse reads short integers directly and roots only heap items" {
    // Integer boundaries around nine digits and i32, negative zero, large
    // and fractional numbers, nested values, escapes, a reviver and
    // malformed numbers. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const nums = ['0', '-0', '7', '-7', '123456789', '-123456789', '999999999', '1234567890', '-2147483648', '2147483647', '2147483648', '-2147483649', '12345678901234567890', '1.5', '-0.0', '1e3', '1E-2', '0.1', '9007199254740993'];
        \\for (const t of nums) { const v = JSON.parse(t); out.push(t + '=' + (Object.is(v, -0) ? '-0' : String(v)) + ':' + typeof v); }
        \\out.push(JSON.stringify(JSON.parse('{"a":1,"b":[1,2,{"c":-0}],"d":"x","e":[true,false,null],"f":{"g":[[]]}}')));
        \\out.push(JSON.stringify(JSON.parse(' { "k\\u0041" : [ 1 , "s" , 3e1 ] } ')));
        \\out.push(JSON.stringify(JSON.parse('[1,2,3]', (k, v) => typeof v === 'number' ? v * 2 : v)));
        \\for (const bad of ['01', '-', '1.', '+1', '[1,]', '{"a":1,}', '1e']) { try { JSON.parse(bad); out.push('ok?' + bad); } catch (e) { out.push(e.constructor.name); } }
        \\let n = 0; for (let i = 0; i < 2000; i++) { const o = JSON.parse('{"a":' + i + ',"b":[' + i + ',"s' + i + '"]}'); n += o.a + o.b[0] + o.b[1].length; } out.push(n);
        \\print(out.join('|'));
    ,
        \\0=0:number|-0=-0:number|7=7:number|-7=-7:number|123456789=123456789:number|-123456789=-123456789:number|999999999=999999999:number|1234567890=1234567890:number|-2147483648=-2147483648:number|2147483647=2147483647:number|2147483648=2147483648:number|-2147483649=-2147483649:number|12345678901234567890=12345678901234567000:number|1.5=1.5:number|-0.0=-0:number|1e3=1000:number|1E-2=0.01:number|0.1=0.1:number|9007199254740993=9007199254740992:number|{"a":1,"b":[1,2,{"c":0}],"d":"x","e":[true,false,null],"f":{"g":[[]]}}|{"kA":[1,"s",30]}|[2,4,6]|SyntaxError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|4006890
        \\
    );
}

test "string-pattern replaceAll builds flat Latin-1 results in one allocation" {
    // Non-overlapping matches, empty patterns and sources, `$` patterns,
    // wide strings, ropes, coerced and callback replacements, regexp
    // arguments and the unchanged-receiver identity. Expected values are a
    // reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\out.push('a-b-c-d'.replaceAll('-', '+'), 'aaaa'.replaceAll('aa', 'b'), 'aaa'.replaceAll('aa', 'X'), 'abc'.replaceAll('', '-'), ''.replaceAll('', 'x'), ''.replaceAll('a', 'x'), 'abc'.replaceAll('z', 'y'), 'abab'.replaceAll('ab', ''));
        \\out.push('a.b.c'.replaceAll('.', '$&$&'), 'x-y'.replaceAll('-', '$$'), 'é-é'.replaceAll('-', '€'), '€x€'.replaceAll('€', 'e'), ('ab' + 'cd'.repeat(3)).replaceAll('cd', 'D'));
        \\out.push('a1a1'.replaceAll(1, 'one'), 'a-b'.replaceAll('-', () => '_'), 'aXbXc'.replaceAll(/X/g, '.'));
        \\try { 'a'.replaceAll(/a/, 'b'); } catch (e) { out.push(e.constructor.name); }
        \\const s = 'abc'; out.push(s.replaceAll('q', 'r') === s);
        \\let n = 0; for (let i = 0; i < 1000; i++) n += ('k' + i + '-v-' + i).replaceAll('-', '--').length; out.push(n);
        \\print(out.join('|'));
    ,
        \\a+b+c+d|bb|Xa|-a-b-c-|x||abc||a..b..c|x$y|é€é|exe|abDDD|aoneaone|a_b|a.b.c|TypeError|true|11780
        \\
    );
}

test "regexp sources are stored directly when already flat" {
    // Literal sources and flags across evaluations, a rope source through
    // the constructor (flattened), compile with a rope, escaped and empty
    // sources. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\for (let i = 0; i < 3; i++) { const r = /a\d+b/gi; out.push(r.source, r.flags, r.lastIndex, r.test('xA12b')); }
        \\const rope = 'x' + 'y'.repeat(3) + '\\d'; const r2 = new RegExp(rope, 'g'); out.push(r2.source, r2.test('xyyy5'));
        \\const r3 = /old/; r3.compile('n' + 'ew'.repeat(2), 'i'); out.push(r3.source, r3.flags, r3.test('NEWEW'));
        \\out.push(String(/\//), new RegExp('').source, RegExp('a/b').source);
        \\let n = 0; for (let i = 0; i < 1000; i++) n += /k(\d)/.exec('k' + (i % 10))[1] | 0; out.push(n);
        \\print(out.join('|'));
    ,
        \\a\d+b|gi|0|true|a\d+b|gi|0|true|a\d+b|gi|0|true|xyyy\d|true|newew|i|true|/\//|(?:)|a\/b|4500
        \\
    );
}

test "relational string comparison orders flat Latin-1 strings by byte" {
    // Every ordered pair of empty, prefix, case-differing, Latin-1, wide
    // and rope strings under < > <= >=, and a default sort. Expected values
    // are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const vals = ['', 'a', 'b', 'ab', 'abc', 'abd', 'B', 'é', 'z', 'zz', '€', 'a€', 'ab' + 'c'.repeat(2), 'Ä', 'ÿ', 'Ā'];
        \\for (const x of vals) for (const y of vals) out.push((x < y ? 'l' : '') + (x > y ? 'g' : '') + (x <= y ? 'L' : '') + (x >= y ? 'G' : ''));
        \\out.push(vals.slice().sort().join(','));
        \\print(out.join(''));
    ,
        \\LGlLlLlLlLlLlLlLlLlLlLlLlLlLlLlLgGLGlLlLlLlLgGlLlLlLlLlLlLlLlLlLgGgGLGgGgGgGgGlLlLlLlLgGgGlLlLlLgGgGlLLGlLlLgGlLlLlLlLlLlLlLlLlLgGgGlLgGLGlLgGlLlLlLlLlLlLlLlLlLgGgGlLgGgGLGgGlLlLlLlLlLgGlLlLlLgGlLlLlLlLlLLGlLlLlLlLlLlLlLlLlLgGgGgGgGgGgGgGLGgGgGlLgGgGgGlLlLgGgGgGgGgGgGgGlLLGlLlLgGgGlLlLlLgGgGgGgGgGgGgGlLgGLGlLgGgGlLlLlLgGgGgGgGgGgGgGgGgGgGLGgGgGgGgGgGgGgGlLgGgGgGgGlLlLlLlLLGgGlLlLlLgGgGlLgGgGlLgGlLlLlLlLlLLGlLlLlLgGgGgGgGgGgGgGlLgGgGlLgGgGLGlLlLgGgGgGgGgGgGgGgGgGgGlLgGgGgGLGlLgGgGgGgGgGgGgGgGgGgGlLgGgGgGgGLG,B,a,ab,abc,abcc,abd,a€,b,z,zz,Ä,é,ÿ,Ā,€
        \\
    );
}

test "Object.prototype.toString assembles short tags on the stack" {
    // Builtin tags for every class, primitives, user tags (non-ASCII, longer
    // than the stack buffer, non-string) and a Proxy of an array. Expected
    // values are a reference engine's.
    try helpers.expectPrints(
        \\const ts = Object.prototype.toString;
        \\const out = [ts.call({}), ts.call([]), ts.call(() => 1), ts.call(null), ts.call(undefined), ts.call(1), ts.call('s'), ts.call(true), ts.call(new Date(0)), ts.call(/x/), ts.call(new Error('e')), (function () { return ts.call(arguments); })(), ts.call(new Map()), ts.call(Symbol()), ts.call(1n), ts.call({ [Symbol.toStringTag]: 'Custom' }), ts.call({ [Symbol.toStringTag]: 'ü€' }), ts.call({ [Symbol.toStringTag]: 'x'.repeat(200) }).length, ts.call({ [Symbol.toStringTag]: 5 }), ts.call(new Proxy([], {})), String({})];
        \\print(out.join('|'));
    ,
        \\[object Object]|[object Array]|[object Function]|[object Null]|[object Undefined]|[object Number]|[object String]|[object Boolean]|[object Date]|[object RegExp]|[object Error]|[object Arguments]|[object Map]|[object Symbol]|[object BigInt]|[object Custom]|[object ü€]|209|[object Object]|[object Array]|[object Object]
        \\
    );
}

test "Number.prototype formatters keep their semantics on the environment-free body" {
    // toFixed / toPrecision / toExponential / toString / toLocaleString on
    // primitives and wrappers, coerced digits, range and receiver errors,
    // call and apply. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const run = (l, f) => { try { out.push(l + ':' + f()); } catch (e) { out.push(l + '!' + e.constructor.name); } };
        \\run('fixed', () => [(1.005).toFixed(2), (123.456).toFixed(1), (0).toFixed(3), (-1.5).toFixed(0), (1e21).toFixed(2), NaN.toFixed(1)].join());
        \\run('prec', () => [(123.456).toPrecision(4), (0.00001).toPrecision(2), (1e21).toPrecision(3)].join());
        \\run('exp', () => [(123.456).toExponential(2), (0).toExponential(), (-5e-7).toExponential(1)].join());
        \\run('tostr', () => [(255).toString(16), (255).toString(2), (3.25).toString()].join());
        \\run('locale', () => (1234.5).toLocaleString().length > 0);
        \\run('boxed', () => new Number(2.5).toFixed(1) + Number.prototype.toFixed.call(new Number(3), 2));
        \\run('coerce', () => (1.25).toFixed({ valueOf() { return 1; } }));
        \\run('rangeFixed', () => (1).toFixed(101));
        \\run('rangeRadix', () => (1).toString(1));
        \\run('badThis', () => Number.prototype.toFixed.call('1', 2));
        \\run('applied', () => Number.prototype.toString.apply(10, [8]));
        \\let n = 0; for (let i = 0; i < 2000; i++) n += (i / 7).toFixed(2).length + i.toString(16).length; out.push(n);
        \\print(out.join('|'));
    ,
        \\fixed:1.00,123.5,0.000,-2,1e+21,NaN|prec:123.5,0.000010,1.00e+21|exp:1.23e+2,0e+0,-5.0e-7|tostr:ff,11111111,3.25|locale:true|boxed:2.53.00|coerce:1.3|rangeFixed!RangeError|rangeRadix!RangeError|badThis!TypeError|applied:12|16958
        \\
    );
}

test "parseInt, parseFloat and JSON run through environment-free bodies" {
    // Prefixes, radixes, coerced arguments, the shared Number.* identities,
    // map callbacks, stringify replacers/indent/BigInt/cycles and a mixed
    // loop. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\out.push(parseInt('12px'), parseInt('0x1F'), parseInt('  -7'), parseInt('z', 36), parseInt(''), parseFloat('3.5e2x'), parseFloat('.5'), parseFloat('-Infinity'), Number.parseInt === parseInt, Number.parseFloat === parseFloat);
        \\out.push(parseInt({ toString() { return '42'; } }), parseInt('10', { valueOf() { return 2; } }), [1, 2, 3].map(parseFloat).join());
        \\out.push(JSON.stringify({ a: [1, 'x', null], b: { c: true } }), JSON.stringify([undefined, () => 1]), JSON.stringify({ k: 1 }, null, 2).length, JSON.stringify('s', (k, v) => v + '!'), JSON.stringify(Object.create(null)));
        \\try { JSON.stringify(1n); } catch (e) { out.push(e.constructor.name); }
        \\const cyc = {}; cyc.self = cyc; try { JSON.stringify(cyc); } catch (e) { out.push(e.constructor.name); }
        \\let n = 0; for (let i = 0; i < 2000; i++) n += parseInt('' + i) + JSON.stringify({ i }).length; out.push(n);
        \\print(out.join('|'));
    ,
        \\12|31|-7|35|NaN|350|0.5|-Infinity|true|true|42|2|1,2,3|{"a":[1,"x",null],"b":{"c":true}}|[null,null]|12|"s!"|{}|TypeError|TypeError|2017890
        \\
    );
}

test "Promise records keep their job order on environment-free bodies" {
    // then/catch/finally ordering, thenables, resolve identity and species,
    // catch through an own then, the static combinators, receiver errors
    // and subclass results. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const log = [];
        \\const p = Promise.resolve(1);
        \\p.then(v => log.push('a' + v)).then(() => log.push('b'));
        \\p.catch(() => log.push('never')).finally(() => log.push('fin'));
        \\Promise.reject(new Error('r')).catch(e => log.push('c:' + e.message));
        \\Promise.resolve({ then(res) { log.push('thenable'); res(5); } }).then(v => log.push('t' + v));
        \\log.push(Promise.resolve(p) === p, Promise.resolve.call(class extends Promise {}, 1) instanceof Promise);
        \\const patched = Promise.resolve(2); patched.then = function (f, r) { log.push('patched-then'); return Promise.prototype.then.call(this, f, r); }; patched.catch(() => 0);
        \\Promise.all([1, Promise.resolve(2)]).then(v => log.push('all:' + v));
        \\Promise.race([new Promise(() => {}), 3]).then(v => log.push('race:' + v));
        \\Promise.allSettled([Promise.reject(1)]).then(v => log.push('settled:' + v[0].status));
        \\Promise.any([Promise.reject(1), 4]).then(v => log.push('any:' + v));
        \\try { Promise.prototype.then.call({}, () => 0); } catch (e) { log.push(e.constructor.name); }
        \\try { Promise.resolve.call(1, 2); } catch (e) { log.push(e.constructor.name); }
        \\class Sub extends Promise {} const sp = Sub.resolve(1).then(x => x); log.push(sp instanceof Sub);
        \\let n = 0; let chain = Promise.resolve(0); for (let i = 0; i < 300; i++) chain = chain.then(x => x + 1); chain.then(v => { n = v; });
        \\
        \\Promise.resolve().then(() => Promise.resolve().then(() => Promise.resolve().then(() => Promise.resolve().then(() => { log.push('n=' + n); print(log.join('|')); }))));
    ,
        \\true|true|patched-then|TypeError|TypeError|true|a1|c:r|thenable|b|fin|t5|all:1,2|race:3|settled:rejected|any:4|n=0
        \\
    );
}

test "Function.prototype.bind and toString keep their semantics on the environment-free body" {
    // Bound this/arguments, name and length, construction through a bound
    // constructor, non-string names, non-callable receivers, source text of
    // plain/generator/class functions. Expected values are a reference
    // engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\function f(a, b) { return [this && this.k, a, b].join(); }
        \\const g = f.bind({ k: 1 }, 2); out.push(g(3), g.name, g.length, new ((function C(x) { this.x = x; }).bind(null, 7))().x);
        \\out.push(f.bind().name, (() => 0).bind(null).name, Object.defineProperty(function q() {}, 'name', { value: 42 }).bind().name);
        \\try { Function.prototype.bind.call({}); } catch (e) { out.push(e.constructor.name); }
        \\out.push(f.toString(), (function* gen() { yield 1; }).toString(), (class A { m() {} }).toString());
        \\try { Function.prototype.toString.call({}); } catch (e) { out.push(e.constructor.name); }
        \\let n = 0; for (let i = 0; i < 1000; i++) n += f.bind(null, i)(1).length; out.push(n);
        \\print(out.join('|'));
    ,
        \\1,2,3|bound f|1|7|bound f|bound |bound |TypeError|function f(a, b) { return [this && this.k, a, b].join(); }|function* gen() { yield 1; }|class A { m() {} }|TypeError|5890
        \\
    );
}

test "for-in snapshots a plain object's keys from its shape in one pass" {
    // Insertion order, non-enumerable own keys shadowing prototype keys,
    // symbols, index keys (general path, ascending first), accessors,
    // deletion and addition during the walk, null prototypes, prototype
    // chains, arrays and strings. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const keys = (o) => { const r = []; for (const k in o) r.push(k); return r.join(','); };
        \\out.push(keys({ b: 1, a: 2, c: 3 }));
        \\const shadow = Object.create({ x: 1, y: 2, z: 3 }); Object.defineProperty(shadow, 'y', { value: 0, enumerable: false }); shadow.w = 4; out.push(keys(shadow));
        \\out.push(keys({ [Symbol('s')]: 1, s: 2 }));
        \\out.push(keys({ b: 1, 2: 'x', a: 2, 1: 'y', '10': 'z' }));
        \\out.push(keys({ get g() { return 1; }, set h(v) {}, i: 0 }));
        \\const del = { a: 1, b: 2, c: 3 }; const seen = []; for (const k in del) { seen.push(k); if (k === 'a') delete del.b; } out.push(seen.join(','));
        \\const add = { a: 1 }; const seen2 = []; for (const k in add) { seen2.push(k); add.z = 1; } out.push(seen2.join(','));
        \\out.push(keys(Object.create(null)), keys(Object.assign(Object.create(null), { q: 1 })));
        \\const chain = Object.create(Object.create({ deep: 1 }, { mid: { value: 1, enumerable: true } })); chain.own = 1; out.push(keys(chain));
        \\out.push(keys(Object.assign([1, 2], { p: 1 })), keys('ab'), keys(new String('xy')));
        \\const proto = { shadowed: 1, kept: 2 }; const o2 = Object.create(proto); Object.defineProperty(o2, 'shadowed', { value: 9, enumerable: false }); out.push(keys(o2));
        \\let n = 0; const hot = { a: 1, b: 2, c: 3, d: 4, e: 5 }; for (let i = 0; i < 2000; i++) for (const k in hot) n += hot[k]; out.push(n);
        \\print(out.join('|'));
    ,
        \\b,a,c|w,x,z|s|1,2,10,b,a|g,h,i|a,c|a||q|own,mid,deep|0,1,p|0,1|0,1|kept|30000
        \\
    );
}

test "dead BigInts freed during the sweep leave survivors and their holders intact" {
    // The sweep frees an unreachable BigInt on the spot instead of parking it
    // for the ordered teardown. Maps keyed by BigInts, wrapper objects, typed
    // arrays and closures die beside them; the expected values are a
    // reference engine's.
    try helpers.expectPrints(
        \\const collect = () => { if (typeof $262 !== "undefined") $262.gc(); };
        \\const out = [];
        \\const keep = [];
        \\// Dead BigInts beside a dying Map keyed by BigInts, BigInt wrapper objects,
        \\// typed arrays and closures holding BigInts; survivors must stay intact.
        \\for (let round = 0; round < 6; round++) {
        \\  const m = new Map();
        \\  for (let i = 0n; i < 300n; i++) m.set(i * 2n ** 70n, Object(i));
        \\  const s = new Set([2n ** 80n + BigInt(round), -(2n ** 64n)]);
        \\  const ta = new BigInt64Array([BigInt(round), -5n]);
        \\  const f = ((b) => () => b + 1n)(2n ** 90n * BigInt(round + 1));
        \\  keep.push(m.get(299n * 2n ** 70n), s.has(-(2n ** 64n)), ta[1], f());
        \\  let t = 0n; for (let i = 0n; i < 2000n; i++) t = (t * 31n + i) % (2n ** 127n - 1n);
        \\  keep.push(t);
        \\  if (round % 2) collect();
        \\}
        \\collect();
        \\out.push(keep.map(String).join(','));
        \\const big = []; for (let i = 0; i < 200; i++) big.push(2n ** BigInt(64 + i)); collect();
        \\let acc = 0n; for (const b of big) acc ^= b; out.push((acc % 1000000007n).toString());
        \\print(out.join('|'));
    ,
        \\299,true,-5,1237940039285380274899124225,151397978888507417697816779386882684511,299,true,-5,2475880078570760549798248449,151397978888507417697816779386882684511,299,true,-5,3713820117856140824697372673,151397978888507417697816779386882684511,299,true,-5,4951760157141521099596496897,151397978888507417697816779386882684511,299,true,-5,6189700196426901374495621121,151397978888507417697816779386882684511,299,true,-5,7427640235712281649394745345,151397978888507417697816779386882684511|386042674
        \\
    );
}

test "error stacks snapshot frames into a stack buffer and fall back past it" {
    // Up to sixteen frames are captured into a stack buffer in one resolver
    // pass; deeper stacks (and `captureStackTrace` skips, which walk the
    // whole stack) take the allocated snapshot. Calls are kept out of tail
    // position so strict-mode tail calls do not fold frames. Expected values
    // are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const saved = Error.stackTraceLimit;
        \\Error.prepareStackTrace = (e, sites) => sites.length + ':' + sites.slice(0, 3).map((s) => s.getFunctionName()).join(',') + ':' + Array.isArray(sites) + ':' + Object.keys(sites).length;
        \\function rec(n, limit) { if (n === 0) { Error.stackTraceLimit = limit; return new Error('x').stack; } const r = rec(n - 1, limit); return r; }
        \\for (const limit of [0, 1, 3, 15, 16, 17, 25, 40]) out.push(rec(60, limit));
        \\function a() { const r = b(); return r; } function b() { const s = new Error("y").stack; return s; }
        \\Error.stackTraceLimit = 2; out.push(a());
        \\const o = {}; Error.stackTraceLimit = 20; Error.captureStackTrace(o); out.push(typeof o.stack);
        \\function capAt(n) { if (n === 0) { const t = {}; Error.captureStackTrace(t, capAt); return t.stack; } const r = capAt(n - 1); return r; }
        \\function outer() { const r = capAt(30); return r; }
        \\Error.stackTraceLimit = 4; out.push(outer());
        \\Error.prepareStackTrace = undefined; Error.stackTraceLimit = 20;
        \\function deep(n) { return n === 0 ? new Error('z').stack.split('\n').filter((l) => l.includes('deep')).length : deep(n - 1) + 0; }
        \\out.push(deep(30), deep(5));
        \\Error.stackTraceLimit = saved;
        \\print(out.join('|'));
    ,
        \\0::true:0|1:rec:true:1|3:rec,rec,rec:true:3|15:rec,rec,rec:true:15|16:rec,rec,rec:true:16|17:rec,rec,rec:true:17|25:rec,rec,rec:true:25|40:rec,rec,rec:true:40|2:b,a:true:2|string|4:capAt,capAt,capAt:true:4|20|6
        \\
    );
}

test "String.prototype.search answers a pristine regexp from the match start" {
    // Built-in exec, lastIndex already +0, neither global nor sticky: the
    // match start is the answer and the legacy statics still update. Each
    // failed precondition takes the observable generic path. Expected values
    // are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\out.push('hello world'.search(/wor/), 'hello'.search(/z/), 'abc'.search(/(b)(c)/), ''.search(/x*/), 'aXbX'.search(/x/i));
        \\'k=v1;q=v2'.search(/q=(v\d)/); out.push(RegExp.$1, RegExp.lastMatch, RegExp.leftContext, RegExp['$`'].length);
        \\'zzz'.search(/nomatch/); out.push(RegExp.$1);
        \\const g = /o/g; g.lastIndex = 3; out.push('foo boo'.search(g), g.lastIndex);
        \\const y = /o/y; out.push('foo'.search(y), y.lastIndex);
        \\const neg = /o/; neg.lastIndex = -0; out.push('foo'.search(neg), Object.is(neg.lastIndex, -0));
        \\const two = /o/; two.lastIndex = 2; out.push('foo'.search(two), two.lastIndex);
        \\const obj = /o/; let reads = 0; obj.lastIndex = { valueOf() { reads++; return 0; } }; out.push('foo'.search(obj), reads, typeof obj.lastIndex);
        \\const custom = /o/; custom.exec = function (s) { return { index: 42 }; }; out.push('foo'.search(custom));
        \\class R extends RegExp { exec(s) { out.push('sub-exec'); return super.exec(s); } } out.push('foo'.search(new R('o')));
        \\const frozen = Object.freeze(/o/); out.push('foo'.search(frozen));
        \\const ro = /o/; Object.defineProperty(ro, 'lastIndex', { writable: false, value: 0 }); out.push('foo'.search(ro));
        \\const ro1 = /o/; Object.defineProperty(ro1, 'lastIndex', { writable: false, value: 1 }); try { 'foo'.search(ro1); } catch (e) { out.push(e.constructor.name); }
        \\out.push('\u{1F600}x'.search(/x/u), 'été'.search(/t/), 'ab'.repeat(5000).concat('c').search(/c/));
        \\const rope = 'abc'.repeat(3) + 'Z' + String(Math.random()).slice(0, 1); out.push(rope.search(/Z/));
        \\print(out.join('|'));
    ,
        \\6|-1|1|0|1|v2|q=v2|k=v1;|5|v2|1|3|-1|0|1|true|1|2|1|0|object|42|sub-exec|1|1|1|TypeError|2|1|10000|9
        \\
    );
}

test "String.prototype.match on a global standard regexp skips the flags string" {
    // Built-in flag getters let the global match read compiled flags and store
    // lastIndex directly; spied getters, a custom exec, an object lastIndex, a
    // frozen lastIndex and sticky regexps keep the generic path. Expected
    // values are a reference engine's.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\out.push(JSON.stringify('a1b2c3'.match(/\d/g)), JSON.stringify('xyz'.match(/\d/g)), JSON.stringify('aaa'.match(/a*?/g)), JSON.stringify('ab'.match(/(?:)/g)));
        \\out.push(JSON.stringify('\u{1F600}\u{1F600}'.match(/(?:)/gu).length), JSON.stringify('\u{1F600}'.match(/(?:)/g).length), JSON.stringify('\u{1F600}x'.match(/./gv)));
        \\const r = /o/g; r.lastIndex = 5; out.push(JSON.stringify('foo boo'.match(r)), r.lastIndex);
        \\'k1 k2 k3'.match(/k(\d)/g); out.push(RegExp.$1, RegExp.lastMatch, RegExp.rightContext);
        \\const ro = /o/g; Object.defineProperty(ro, 'lastIndex', { writable: false, value: 0 }); try { 'foo'.match(ro); out.push('no-throw'); } catch (e) { out.push(e.constructor.name, ro.lastIndex); }
        \\const sticky = /o/gy; out.push(JSON.stringify('oox'.match(sticky)), sticky.lastIndex);
        \\const flagsSpy = /o/g; let fl = 0; Object.defineProperty(flagsSpy, 'flags', { get() { fl++; return 'g'; } }); out.push(JSON.stringify('foo'.match(flagsSpy)), fl);
        \\let st = 0; const desc = Object.getOwnPropertyDescriptor(RegExp.prototype, 'sticky');
        \\Object.defineProperty(RegExp.prototype, 'sticky', { get() { st++; return desc.get.call(this); }, configurable: true });
        \\out.push(JSON.stringify('foo'.match(/o/g)), st); Object.defineProperty(RegExp.prototype, 'sticky', desc);
        \\const ex = /o/g; ex.exec = function (s) { out.push('exec'); return null; }; out.push(JSON.stringify('foo'.match(ex)));
        \\const objLi = /o/g; objLi.lastIndex = { valueOf() { out.push('valueOf'); return 0; } }; out.push(JSON.stringify('foo'.match(objLi)), objLi.lastIndex);
        \\out.push(JSON.stringify(('ab'.repeat(3) + 'c').match(/b/g)), 'q'.repeat(2000).match(/q/g).length);
        \\print(out.join('|'));
    ,
        \\["1","2","3"]|null|["","","",""]|["","",""]|3|3|["😀","x"]|["o","o","o","o"]|0|3|k3||TypeError|0|["o","o"]|0|["o","o"]|1|["o","o"]|1|exec|null|["o","o"]|0|["b","b","b"]|2000
        \\
    );
}

test "JSON.parse reads a flat ASCII input in place" {
    // ASCII flat sources feed the simple parser without a native copy;
    // Latin-1, wide and rope sources, revivers, rejected inputs and sources
    // the simple parser declines take the copied path. Expected values are a
    // reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const show = (v) => JSON.stringify(v);
        \\out.push(show(JSON.parse('{"a":1,"b":[1,2],"c":{"d":"x"}}')), show(JSON.parse(' [ true , false , null ] ')));
        \\out.push(show(JSON.parse('"café"')), show(JSON.parse('{"é":"è"}')), show(JSON.parse('["中文"]')));
        \\out.push(show(JSON.parse('{"e":"\\u0041\\n","n":-1.5e3,"z":0}')), show(JSON.parse('{"a":1,"a":2}')), show(JSON.parse('{"__proto__":1}')));
        \\const rope = '{"r":' + String(Math.floor(Math.random() * 0)) + ',"s":"' + 'q'.repeat(3) + '"}'; out.push(show(JSON.parse(rope)));
        \\out.push(show(JSON.parse('{"k":[1,{"x":[2,3]}]}', (k, v) => (typeof v === 'number' ? v * 10 : v))));
        \\for (const bad of ['{', '{"a":}', '[1,]', '01', '"\u0001"', '{"a":1}x', '']) { try { JSON.parse(bad); out.push('ok?'); } catch (e) { out.push(e.constructor.name); } }
        \\const big = '[' + Array.from({ length: 3000 }, (_, i) => '{"i":' + i + ',"s":"v' + i + '"}').join(',') + ']';
        \\let sum = 0; for (let r = 0; r < 5; r++) { const a = JSON.parse(big); for (const o of a) sum += o.i + o.s.length; } out.push(sum);
        \\const deep = '['.repeat(200) + ']'.repeat(200); out.push(show(JSON.parse(deep)).length);
        \\print(out.join('|'));
    ,
        \\{"a":1,"b":[1,2],"c":{"d":"x"}}|[true,false,null]|"café"|{"é":"è"}|["中文"]|{"e":"A\n","n":-1500,"z":0}|{"a":2}|{"__proto__":1}|{"r":0,"s":"qqq"}|{"k":[10,{"x":[20,30]}]}|SyntaxError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|22561950|400
        \\
    );
}

test "iterator results come from the realm's cached value/done shape" {
    // Generator, Map, Set, Array, String and helper results are built from one
    // shared hashed shape. Mutating a result (delete, freeze, extra keys,
    // prototype or attribute changes) must clone, leaving later results
    // intact. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\const desc = (o) => JSON.stringify(Object.getOwnPropertyDescriptors(o));
        \\function* g() { yield 1; yield { k: 2 }; return 'r'; }
        \\const it = g();
        \\const r1 = it.next();
        \\out.push(desc(r1), Object.keys(r1).join(), Object.getPrototypeOf(r1) === Object.prototype, r1.hasOwnProperty('done'));
        \\delete r1.value; out.push(Object.keys(r1).join());
        \\const r2 = it.next(); out.push(desc(r2), r2.value.k);
        \\Object.freeze(r2); const r3 = it.next(); out.push(desc(r3), Object.isFrozen(r3), Object.isExtensible(r3));
        \\r3.extra = 1; Object.setPrototypeOf(r3, null); out.push(Object.keys(r3).join(), Object.getPrototypeOf(r3));
        \\const r4 = it.next(); out.push(desc(r4), Object.getPrototypeOf(r4) === Object.prototype, 'extra' in r4);
        \\Object.defineProperty(r4, 'done', { value: 5, writable: false }); const r5 = g().next(); out.push(desc(r5));
        \\const m = new Map([[1, 'a']]).entries(); out.push(desc(m.next()), desc(m.next()));
        \\const s = new Set(['x']).values(); out.push(desc(s.next()));
        \\const a = [7][Symbol.iterator](); out.push(desc(a.next()), desc(a.next()));
        \\const str = 'é'[Symbol.iterator](); out.push(desc(str.next()));
        \\const helper = [1, 2].values().map((x) => x * 3); out.push(desc(helper.next()));
        \\const lit = { value: 1, done: false }; out.push(Object.keys(lit).join() === Object.keys(g().next()).join());
        \\let sum = 0; for (let i = 0; i < 20000; i++) { const r = g().next(); sum += r.value; if (i % 5000 === 0) { r.q = i; delete r.done; } } out.push(sum);
        \\const keep = []; function* big() { for (let i = 0; i < 3000; i++) yield { i }; } const bi = big(); let rr; while (!(rr = bi.next()).done) keep.push(rr); out.push(keep.length, keep[1234].value.i, desc(keep[0]).length);
        \\print(out.join('|'));
    ,
        \\{"value":{"value":1,"writable":true,"enumerable":true,"configurable":true},"done":{"value":false,"writable":true,"enumerable":true,"configurable":true}}|value,done|true|true|done|{"value":{"value":{"k":2},"writable":true,"enumerable":true,"configurable":true},"done":{"value":false,"writable":true,"enumerable":true,"configurable":true}}|2|{"value":{"value":"r","writable":true,"enumerable":true,"configurable":true},"done":{"value":true,"writable":true,"enumerable":true,"configurable":true}}|false|true|value,done,extra||{"value":{"writable":true,"enumerable":true,"configurable":true},"done":{"value":true,"writable":true,"enumerable":true,"configurable":true}}|true|false|{"value":{"value":1,"writable":true,"enumerable":true,"configurable":true},"done":{"value":false,"writable":true,"enumerable":true,"configurable":true}}|{"value":{"value":[1,"a"],"writable":true,"enumerable":true,"configurable":true},"done":{"value":false,"writable":true,"enumerable":true,"configurable":true}}|{"value":{"writable":true,"enumerable":true,"configurable":true},"done":{"value":true,"writable":true,"enumerable":true,"configurable":true}}|{"value":{"value":"x","writable":true,"enumerable":true,"configurable":true},"done":{"value":false,"writable":true,"enumerable":true,"configurable":true}}|{"value":{"value":7,"writable":true,"enumerable":true,"configurable":true},"done":{"value":false,"writable":true,"enumerable":true,"configurable":true}}|{"value":{"writable":true,"enumerable":true,"configurable":true},"done":{"value":true,"writable":true,"enumerable":true,"configurable":true}}|{"value":{"value":"é","writable":true,"enumerable":true,"configurable":true},"done":{"value":false,"writable":true,"enumerable":true,"configurable":true}}|{"value":{"value":3,"writable":true,"enumerable":true,"configurable":true},"done":{"value":false,"writable":true,"enumerable":true,"configurable":true}}|true|20000|3000|1234|158
        \\
    );
}

test "plain calls of bound bytecode functions run as Machine entries" {
    // The call window is rewritten in place to the method call [[Call]]
    // performs on a bound function. Sloppy and strict this, arguments,
    // new.target, class and native targets, bound chains, arrows, throws,
    // deep and strict-tail recursion, and 13-argument lists. Expected values
    // are a reference engine's (the tail depth stays within its stack).
    try helpers.expectPrints(
        \\const out = [];
        \\function sloppy(a, b) { return [typeof this, this === globalThis, a, b, arguments.length, new.target === undefined].join(); }
        \\const s1 = sloppy.bind(undefined, 1); const s2 = sloppy.bind(5, 1, 2); const s3 = sloppy.bind('x');
        \\out.push(s1(), s1(9), s2(), s2(7, 8), s3());
        \\function strictF(a) { 'use strict'; return [this === undefined ? 'undef' : typeof this, a, arguments.length].join(); }
        \\out.push(strictF.bind(undefined)(4), strictF.bind(null, 1)(2), strictF.bind(3)());
        \\const arrow = ((x) => (y) => x + y + String(this))(1); out.push(arrow.bind({ k: 1 }, 2)());
        \\class C { constructor() { this.v = 1; } } const bc = C.bind(null); try { bc(); out.push('no'); } catch (e) { out.push(e.constructor.name); } out.push(new bc().v);
        \\const nested = sloppy.bind(1, 'a').bind(2, 'b'); out.push(nested('c'));
        \\const native = Math.max.bind(null, 5); out.push(native(3, 9));
        \\function thrower(m) { throw new Error('boom ' + m); }
        \\const bt = thrower.bind(null, 'q'); try { bt(); } catch (e) { out.push(e.message, e.stack.split('\n').filter((l) => l.includes('thrower')).length); }
        \\function rec(n) { if (n === 0) return 0; const r = brec(n - 1); return r + 1; } const brec = rec.bind(null); out.push(brec(2000));
        \\let depth = 0; function inf() { depth++; const r = binf(); return r; } const binf = inf.bind(null); try { binf(); } catch (e) { out.push(e instanceof Error, depth > 100); }
        \\function many(...xs) { return xs.join('.'); } const bm = many.bind(null, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10); out.push(bm(11, 12, 13), bm());
        \\function tail(n) { 'use strict'; return n === 0 ? 'tail-done' : btail(n - 1); } const btail = tail.bind(null); out.push(btail(1000));
        \\function useArgs(a) { arguments[0] = 'changed'; return a; } out.push(useArgs.bind(null, 'orig')());
        \\const obj = { m: function (x) { return this.tag + x; }, tag: 'T' }; const bmeth = obj.m.bind({ tag: 'B' }); obj.f = bmeth; out.push(obj.f('1'), bmeth.call({ tag: 'C' }, '2'), bmeth.apply(null, ['3']));
        \\let sum = 0; const add = function (a, b) { return a + b + this.k; }.bind({ k: 1 }, 2); for (let i = 0; i < 1000; i++) sum += add(i); out.push(sum);
        \\function gen() { return [1, 2]; } const bg = gen.bind(null); const [ga, gb] = bg(); out.push(ga + gb);
        \\print(out.join("|"));
    ,
        \\object,true,1,,1,true|object,true,1,9,2,true|object,false,1,2,2,true|object,false,1,2,4,true|object,false,,,0,true|undef,4,1|object,1,2|number,,0|3[object Object]|TypeError|1|object,false,a,b,3,true|9|boom q|1|2000|true|true|1.2.3.4.5.6.7.8.9.10.11.12.13|1.2.3.4.5.6.7.8.9.10|tail-done|changed|B1|B2|B3|502500|3
        \\
    );
}

test "method calls of bound bytecode functions run as Machine entries" {
    // The method window's own receiver is replaced by the bound this, as
    // [[Call]] of a bound function ignores thisArgument. Computed keys, class
    // methods, strict targets, deep recursion, bound chains, native targets
    // and throws. Expected values are a reference engine's.
    try helpers.expectPrints(
        \\const out = [];
        \\function show(a, b) { return [typeof this, this && this.tag, a, b, arguments.length].join(); }
        \\function strictShow(a) { 'use strict'; return [this === undefined ? 'undef' : typeof this, a].join(); }
        \\const holder = { tag: 'H', b0: show.bind({ tag: 'B0' }), b2: show.bind({ tag: 'B2' }, 1, 2), s: strictShow.bind(undefined), sn: strictShow.bind(null, 'n') };
        \\out.push(holder.b0(), holder.b0('x', 'y'), holder.b2(), holder.b2(3), holder.s(5), holder.sn(), holder['b0']('k'));
        \\const key = 'b2'; out.push(holder[key]('z'));
        \\class K { m(x) { return this.v + x; } } const k = new K(); k.v = 10; const bm = k.m.bind({ v: 100 }); const other = { v: 1, bm }; out.push(other.bm(5));
        \\function rec(n) { if (n === 0) return 0; const r = o.f(n - 1); return r + 1; } const o = { f: rec.bind(null) }; out.push(o.f(3000));
        \\let total = 0; const acc = { add: function (a, b) { return a + b + this.k; }.bind({ k: 2 }, 3) }; for (let i = 0; i < 1000; i++) total += acc.add(i); out.push(total);
        \\const chain = { c: show.bind({ tag: 'c1' }, 'p').bind({ tag: 'c2' }, 'q') }; out.push(chain.c());
        \\const nat = { mx: Math.max.bind(null, 4) }; out.push(nat.mx(1, 8));
        \\function thrower() { throw new TypeError('t'); } const th = { t: thrower.bind(null) }; try { th.t(); } catch (e) { out.push(e.name); }
        \\print(out.join('|'));
    ,
        \\object,B0,,,0|object,B0,x,y,2|object,B2,1,2,2|object,B2,1,2,3|undef,5|object,n|object,B0,k,,1|object,B2,1,2,3|105|3000|504500|object,c1,p,q,2|8|TypeError
        \\
    );
}

test "iterator payloads are GC cells that owe a destructor only for key snapshots and collection cursors" {
    try helpers.expectPrintsFresh(
        \\const gc = () => $262.gc();
        \\let sum = 0;
        \\for (let i = 0; i < 2000; i++) { const [a, b] = [i, 1]; sum += a + b; }
        \\const proto = { p: 1, q: 2 }; const o = Object.create(proto); o.x = 3;
        \\let keys = "";
        \\for (let i = 0; i < 300; i++) { for (const k in o) { if (i === 0) keys += k; } }
        \\const m = new Map([[1, "a"], [2, "b"], [3, "c"]]);
        \\for (let i = 0; i < 300; i++) { const it = m.keys(); it.next(); }
        \\const s = new Set([1, 2, 3]);
        \\for (let i = 0; i < 300; i++) { const it = s.values(); it.next(); }
        \\gc(); gc();
        \\m.delete(2); s.delete(2); m.set(4, "d"); s.add(4);
        \\print(sum, keys, [...m.keys()].join(), [...s].join(), [...m.values()].join());
        \\const live = m.entries(); live.next(); gc(); m.delete(3);
        \\print(JSON.stringify(live.next().value), JSON.stringify(live.next()));
    ,
        \\2001000 xpq 1,3,4 1,3,4 a,c,d
        \\[4,"d"] {"done":true}
        \\
    );
}

test "for-in key snapshots of up to eight keys live in the iterator payload" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const gcEvery = () => $262.gc();
        \\const run = (o) => { const ks = []; for (const k in o) ks.push(k); return ks.join(""); };
        \\const proto = { p: 1, q: 2, a: 9 };
        \\const small = Object.create(proto); small.a = 1; small.b = 2;
        \\gcEvery(); out.push(run(small));
        \\const big = {}; for (const c of "abcdefghijk") big[c] = 1;
        \\out.push(run(big));
        \\const eight = { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8 };
        \\out.push(run(eight));
        \\const del = { a: 1, b: 2, c: 3 }; const seen = [];
        \\for (const k in del) { seen.push(k); delete del.b; } out.push(seen.join(""));
        \\const hidden = Object.create({ x: 1, y: 2 }); Object.defineProperty(hidden, "x", { value: 0, enumerable: false }); hidden.z = 3;
        \\out.push(run(hidden));
        \\const nested = { a: 1, b: 2 }; const pairs = [];
        \\for (const i in nested) for (const j in nested) pairs.push(i + j);
        \\out.push(pairs.join(","));
        \\const chain = Object.create(Object.create({ deep: 1, mid: 0 }, { mid: { value: 1, enumerable: true } })); chain.own = 1;
        \\out.push(run(chain));
        \\print(out.join("|"));
    ,
        \\abpq|abcdefghijk|abcdefgh|ac|zy|aa,ab,ba,bb|ownmiddeep
        \\
    );
}

test "rest parameters build their array from the realm's initial array shape" {
    try helpers.expectPrintsFresh(
        \\function f(a, ...r) { return r; }
        \\const x = f(1, 2, 3), y = f(1), z = f();
        \\Array.prototype.extra = function () { return "E" + this.length; };
        \\print(JSON.stringify([x, y, z]), Array.isArray(x), Object.getPrototypeOf(x) === Array.prototype, x.extra(), y.extra(), z.length);
        \\x.push(9); print(x.join(), Object.getOwnPropertyNames(x).join());
        \\function g(...r) { r[5] = 1; return r.length; } print(g(1, 2));
        \\function h(...r) { return arguments.length + ":" + r.length; } print(h(1, 2, 3));
        \\const o = { m(...r) { return r.map((v) => v * 2).join(); } }; print(o.m(1, 2, 3));
    ,
        \\[[2,3],[],[]] true true E2 E0 0
        \\2,3,9 0,1,2,length
        \\6
        \\3:3
        \\2,4,6
        \\
    );
}

test "class private names resolve when the declaration scan is deferred to the first private name" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const se = (src) => { try { new Function(src); return "ok"; } catch (e) { return e.constructor.name; } };
        \\class A { m() { return this.#x + A.#s(); } #x = 1; static #s() { return 2; } has(o) { return #x in o; } opt(o) { return o?.#x; } }
        \\out.push(new A().m(), new A().has(new A()), new A().has({}), new A().opt(null), new A().opt(new A()));
        \\class O { #o = 10; make() { const self = this; return class I extends (self.#o, Object) { #i = 5; get(v) { return v.#i + self.#o; } }; } }
        \\const I = new O().make(); out.push(new I().get(new I()));
        \\class G { get #p() { return this.v; } set #p(x) { this.v = x * 2; } run() { this.#p = 4; return this.#p; } }
        \\out.push(new G().run());
        \\class N { #a = 1; f() { const g = () => function () { return this.#a; }; return g().call(this); } }
        \\out.push(new N().f());
        \\const T = `${class { #t = 7; t() { return this.#t; } }.name}|${(new (class { #q = 3; q() { return `${this.#q}`; } })()).q()}`;
        \\out.push(T);
        \\class D { a = 1; b() { return 2 / 3 > 0 ? /x{2}/.test("xx") : 0; } #late = 9; c() { return this.#late; } }
        \\out.push(new D().c(), new D().b());
        \\class Outer { m() { class Inner { #n = 1; k() { return this.#n; } } return new Inner().k() + this.#later; } #later = 20; }
        \\out.push(new Outer().m());
        \\out.push(se("class X { m() { return this.#nope; } }"));
        \\out.push(se("class X { #a; #a; }"));
        \\out.push(se("class X { m() { class Y { #y; } return this.#y; } }"));
        \\out.push(se("this.#x"));
        \\out.push(se("class X { #a; m() { return #a in {}; } }"));
        \\out.push(se("class X { static #s; m() { class Y extends (X.#s, Object) {} } }"));
        \\out.push(se("class X { get #g() {} set #g(v) {} static #h() {} }"));
        \\out.push(se("class X { #m() {} get #m() {} }"));
        \\print(out.join(","));
    ,
        \\3,true,false,,1,15,8,1,|3,9,true,21,SyntaxError,SyntaxError,SyntaxError,SyntaxError,ok,ok,ok,SyntaxError
        \\
    );
}

test "ToPrimitive skips the @@toPrimitive lookup only on a provably ordinary chain without it" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const t = (f) => { try { return String(f()); } catch (e) { return e.constructor.name; } };
        \\out.push(t(() => [1, 2] + ""), t(() => `${[3]}`), t(() => +[7]), t(() => ({}) + ""));
        \\out.push(t(() => { const o = { [Symbol.toPrimitive](h) { return "own:" + h; } }; return `${o}|${+o}|${o + ""}`; }));
        \\out.push(t(() => { const p = { [Symbol.toPrimitive]() { return 5; } }; const o = Object.create(p); return o * 2; }));
        \\out.push(t(() => { const p = {}; Object.defineProperty(p, Symbol.toPrimitive, { get() { return () => "getter"; } }); return Object.create(p) + ""; }));
        \\out.push(t(() => { Array.prototype[Symbol.toPrimitive] = function (h) { return "arr-" + h; }; const r = [1] + "|" + String([2]); delete Array.prototype[Symbol.toPrimitive]; return r; }));
        \\out.push(t(() => { Object.prototype[Symbol.toPrimitive] = () => "objproto"; const r = ({}) + "" + [9]; delete Object.prototype[Symbol.toPrimitive]; return r; }));
        \\out.push(t(() => { const o = Object.create(null); o.toString = () => "nullproto"; return o + ""; }));
        \\out.push(t(() => Object.create(null) + ""));
        \\out.push(t(() => new Proxy({}, { get(t, k) { return k === Symbol.toPrimitive ? () => "proxy" : undefined; } }) + ""));
        \\out.push(t(() => new Date(0) - 0), t(() => typeof (new Date(0) + 1)), t(() => Object(Symbol("s")) + ""));
        \\out.push(t(() => { const o = { [Symbol.toPrimitive]: null, toString() { return "nullTP"; } }; return o + ""; }));
        \\out.push(t(() => { const o = { [Symbol.toPrimitive]: 1 }; return o + ""; }));
        \\out.push(t(() => { const o = { [Symbol.toPrimitive]() { return {}; } }; return o + ""; }));
        \\out.push(t(() => { const o = { valueOf() { return 42; } }; return o * 1 + "|" + `${o}`; }));
        \\out.push(t(() => [1, [2, [3]]] + ""), t(() => [null, undefined, 1] + ""));
        \\print(out.join(" ; "));
    ,
        \\1,2 ; 3 ; 7 ; [object Object] ; own:string|NaN|own:default ; 10 ; getter ; arr-default|arr-string ; objprotoobjproto ; nullproto ; TypeError ; proxy ; 0 ; string ; TypeError ; nullTP ; TypeError ; TypeError ; 42|[object Object] ; 1,2,3 ; ,,1
        \\
    );
}

test "Object.prototype.toString returns the cached body for common builtin tags" {
    try helpers.expectPrintsFresh(
        \\const ts = Object.prototype.toString;
        \\const r = [ts.call({}), ts.call([]), ts.call(function () {}), ts.call(undefined), ts.call(null), ts.call(1), ts.call("s"),
        \\  ts.call(new Date(0)), ts.call(/x/), ts.call(new Map()), ts.call({ [Symbol.toStringTag]: "Object" }), ts.call({ [Symbol.toStringTag]: "Custom" }),
        \\  ts.call(new Proxy([], {})), ts.call((function () { return arguments; })()), String({}), `${{}}`, ({}) + "!"];
        \\const a = ts.call({}), b = ts.call({});
        \\r.push(a === b, a.length, (a + "x").length, a.slice(1, 7), a.toUpperCase());
        \\print(r.join("|"));
    ,
        \\[object Object]|[object Array]|[object Function]|[object Undefined]|[object Null]|[object Number]|[object String]|[object Date]|[object RegExp]|[object Map]|[object Object]|[object Custom]|[object Array]|[object Arguments]|[object Object]|[object Object]|[object Object]!|true|15|16|object|[OBJECT OBJECT]
        \\
    );
}

test "fast array join with the default, custom, long and multibyte separators" {
    try helpers.expectPrintsFresh(
        \\const r = [[1, 2, 3].join(), [1, 2, 3].join("-"), [].join(), [null, undefined, 1].join(), ["a", "bé", "c"].join("→"), [1.5, -0, 1e21, true, 10n].join(" "),
        \\  new Array(5).join("x"), [1, 2].join(""), String([1, [2, 3]]), [1, 2].join(undefined), Array.from({ length: 3000 }, (_, i) => i).join().length,
        \\  ["x".repeat(5000), "y"].join("|").length, [1, 2].join("sep".repeat(2000)).length];
        \\print(r.join(" # "));
    ,
        \\1,2,3 # 1-2-3 #  # ,,1 # a→bé→c # 1.5 0 1e+21 true 10 # xxxx # 12 # 1,2,3 # 1,2 # 13889 # 5002 # 6002
        \\
    );
}

test "concat reads @@isConcatSpreadable only off an ordinary chain that lacks it" {
    try helpers.expectPrintsFresh(
        \\const s = Symbol.isConcatSpreadable, r = [];
        \\r.push(JSON.stringify([1].concat([2, 3], 4, [[5]])));
        \\const noSpread = [7, 8]; noSpread[s] = false; r.push(JSON.stringify([1].concat(noSpread).length));
        \\const like = { length: 2, 0: "a", 1: "b", [s]: true }; r.push(JSON.stringify([0].concat(like)));
        \\Array.prototype[s] = false; r.push([1].concat([2, 3]).length); delete Array.prototype[s];
        \\Object.prototype[s] = true; r.push(JSON.stringify([1].concat({ length: 1, 0: "o" }))); delete Object.prototype[s];
        \\const getterObj = {}; Object.defineProperty(getterObj, s, { get() { r.push("got"); return false; } }); r.push([1].concat(getterObj).length);
        \\r.push([1].concat(new Proxy([9, 10], {})).length);
        \\r.push(JSON.stringify([1].concat("str", null, undefined, 5n === 5n)));
        \\print(r.join("|"));
    ,
        \\[1,2,3,4,[5]]|2|[0,"a","b"]|2|[1,"o"]|got|2|3|[1,"str",null,null,true]
        \\
    );
}

test "ASCII case mapping of flat, sliced, rope, long and non-ASCII strings" {
    try helpers.expectPrintsFresh(
        \\const big = "aB".repeat(40000);
        \\const r = ["hello World".toUpperCase(), "HeLLo".toLowerCase(), "".toUpperCase(), "café".toUpperCase(), "STRASSE ß".toUpperCase(), "ÀÉÎ".toLowerCase(),
        \\  ("ab" + "cd" + "ef").toUpperCase(), "xyzXYZ".slice(1, 5).toUpperCase(), "İ".toLowerCase().length, big.toUpperCase().slice(0, 4), big.toLowerCase().length,
        \\  "a1-_ !~".toUpperCase(), String.prototype.toUpperCase.call(123), "Σ".toLowerCase()];
        \\print(r.join("|"));
    ,
        \\HELLO WORLD|hello||CAFÉ|STRASSE SS|àéî|ABCDEF|YZXY|2|ABAB|80000|A1-_ !~|123|σ
        \\
    );
}

test "a promoted generator or async frame that parks young values stays remembered" {
    try helpers.expectPrintsFresh(
        \\const gc = () => $262.gc();
        \\function* g() { const keep = []; for (let i = 0; i < 300; i++) { const o = { i, s: "v" + i, box: [i] }; keep.push(o); const back = yield o; if (back) keep.push(back); } return keep.length; }
        \\const it = g(); it.next(); gc();
        \\let sum = 0;
        \\for (let i = 0; i < 299; i++) { const r = it.next(i % 3 ? { fresh: i } : undefined); sum += r.value.i + r.value.box[0]; if (i % 25 === 0) gc(); }
        \\const last = it.next();
        \\const out = [sum, last.done, last.value];
        \\async function a() { let acc = []; for (let i = 0; i < 100; i++) { const o = { n: i, t: "a" + i }; await null; acc.push(o.t.length + o.n); if (i % 10 === 0) gc(); } return acc.reduce((x, y) => x + y, 0); }
        \\a().then((v) => { out.push(v); print(out.join(",")); });
    ,
        \\89700,true,499,5240
        \\
    );
}

test "async generator Await handlers resume through payload-free callbacks across collections" {
    try helpers.expectPrintsFresh(
        \\const gc = () => $262.gc();
        \\const log = [];
        \\async function* g() {
        \\  for (let i = 0; i < 40; i++) {
        \\    const v = await Promise.resolve({ i });
        \\    if (i % 7 === 0) gc();
        \\    try { yield v.i * 2; } finally { if (i === 39) log.push("fin"); }
        \\  }
        \\  const r = await Promise.reject(new Error("boom")).catch((e) => e.message);
        \\  return r;
        \\}
        \\(async () => {
        \\  let sum = 0;
        \\  for await (const x of g()) sum += x;
        \\  log.push(sum);
        \\  const it = g(); await it.next(); log.push(JSON.stringify(await it.return(7)));
        \\  const bad = (async function* () { await null; throw new Error("in"); })();
        \\  try { await bad.next(); } catch (e) { log.push(e.message); }
        \\  print(log.join(","));
        \\})();
    ,
        \\fin,1560,{"value":7,"done":true},in
        \\
    );
}

test "bound functions are born in the shared length/name shape" {
    try helpers.expectPrintsFresh(
        \\const r = [];
        \\function f(a, b, c = 1) { return [this && this.k, a, b, c].join(); }
        \\const g = f.bind({ k: 7 }, 1);
        \\r.push(g(2), g.name, g.length, JSON.stringify(Object.getOwnPropertyNames(g)), JSON.stringify(Object.getOwnPropertyDescriptor(g, "name")));
        \\const h = g.bind(null, 3); r.push(h(), h.name, h.length);
        \\const noLen = function () {}; delete noLen.length; r.push(noLen.bind().length);
        \\const weird = function () {}; Object.defineProperty(weird, "length", { value: 2.5 }); r.push(weird.bind(null, 1).length);
        \\Object.defineProperty(weird, "name", { value: 42 }); r.push(JSON.stringify(weird.bind().name));
        \\const proto = { marker: 1 }; const t = function () {}; Object.setPrototypeOf(t, proto); r.push(Object.getPrototypeOf(Function.prototype.bind.call(t)) === proto);
        \\const nullProto = function () {}; Object.setPrototypeOf(nullProto, null); r.push(Object.getPrototypeOf(Function.prototype.bind.call(nullProto)) === null);
        \\class C { constructor(x) { this.x = x; } } const BC = C.bind(null, 5); r.push(new BC().x, new BC() instanceof C, BC.name);
        \\const bx = f.bind(); delete bx.name; bx.length = 9; r.push(bx.name, bx.length, JSON.stringify(Object.getOwnPropertyNames(bx)));
        \\const p = new Proxy(f, {}); r.push(p.bind(null, 1, 2)(), p.bind().name);
        \\print(r.join("|"));
    ,
        \\7,1,2,1|bound f|1|["length","name"]|{"value":"bound f","writable":false,"enumerable":false,"configurable":true}|7,1,3,1|bound bound f|0|0|1|"bound "|true|true|5|true|bound C||2|["length"]|,1,2,1|bound f
        \\
    );
}

test "CallSites and Error stacks keep their records across promotion and GC" {
    // A CallSite and an Error each carry a small single-role record; giving
    // either another role (captureStackTrace on a CallSite, a stack recaptured
    // on a plain object that already has the general payload) must carry the
    // record's fields over.
    try helpers.expectPrints(
        \\let sites;
        \\Error.prepareStackTrace = (e, s) => { sites = s; return "formatted"; };
        \\function inner() { return new Error("x"); }
        \\function outer() { return inner(); }
        \\const err = outer();
        \\print(err.stack);
        \\$262.gc(); $262.gc();
        \\const site = sites[0];
        \\print(site.getFunctionName(), typeof site.getFileName(), site.getLineNumber() > 0, site.isNative());
        \\delete Error.prepareStackTrace;
        \\Error.captureStackTrace(site);
        \\print(typeof site.stack, site.getFunctionName(), site.getLineNumber() > 0);
        \\$262.gc();
        \\print(sites[1].getFunctionName(), site.getFunctionName());
        \\const again = new Error("y");
        \\Error.captureStackTrace(again);
        \\Error.captureStackTrace(again);
        \\print(typeof again.stack, again.stack.startsWith("    at "));
        \\const plain = {};
        \\Error.captureStackTrace(plain);
        \\Error.captureStackTrace(plain);
        \\print(typeof plain.stack);
        \\
    ,
        \\formatted
        \\inner string true false
        \\string inner true
        \\outer inner
        \\string true
        \\string
        \\
    );
}

test "Error instances born in the shared message shape keep message semantics" {
    try helpers.expectPrints(
        \\const e = new Error({ toString() { return "m"; } });
        \\const d = Object.getOwnPropertyDescriptor(e, "message");
        \\print(d.value, d.writable, d.enumerable, d.configurable, Object.keys(e).length);
        \\try { new Error({ toString() { throw new RangeError("boom"); } }); } catch (x) { print(x.name, x.message); }
        \\const c = new TypeError("t", { cause: 7 });
        \\print(c.message, c.cause, Object.getOwnPropertyNames(c).join());
        \\class MyError extends Error {}
        \\const m = new MyError("sub");
        \\print(m instanceof MyError, m.message, Object.getPrototypeOf(m) === MyError.prototype);
        \\function F() {}
        \\F.prototype = { tag: "custom" };
        \\const r = Reflect.construct(Error, ["re"], F);
        \\print(r.tag, r.message, Object.getPrototypeOf(r) === F.prototype);
        \\const u = new Error();
        \\print(Object.getOwnPropertyNames(u).includes("message"), u.message === "");
        \\e.message = "changed"; delete c.message;
        \\print(e.message, c.message, new Error("again").message);
        \\
    ,
        \\m true false true 0
        \\RangeError boom
        \\t 7 message,cause
        \\true sub true
        \\custom re true
        \\false true
        \\changed  again
        \\
    );
}

test "collection get/has keep receiver checks and key semantics on the direct path" {
    try helpers.expectPrints(
        \\const m = new Map([[1, "a"], [NaN, "n"], [0, "z"]]);
        \\const s = new Set(["x", -0]);
        \\const k = {};
        \\const wm = new WeakMap([[k, 5]]);
        \\const ws = new WeakSet([k]);
        \\print(m.get(1), m.get(NaN), m.get(-0), m.get(2), m.has(NaN), m.get());
        \\print(s.has("x"), s.has(0), s.has("y"), wm.get(k), wm.get({}), wm.get(1), wm.has(k), ws.has(k), ws.has(1));
        \\const tryIt = (f) => { try { f(); print("no throw"); } catch (e) { print(e.name, e.message); } };
        \\tryIt(() => Map.prototype.get.call(wm, k));
        \\tryIt(() => WeakMap.prototype.get.call(m, 1));
        \\tryIt(() => Set.prototype.has.call(m, 1));
        \\tryIt(() => Map.prototype.has.call(1, 1));
        \\tryIt(() => WeakSet.prototype.has.call({}, k));
        \\print(Map.prototype.get.call(m, 1), Set.prototype.has.call(s, "x"));
        \\
    ,
        \\a n z undefined true undefined
        \\true true false 5 undefined undefined true true false
        \\TypeError Map object expected
        \\TypeError WeakMap object expected
        \\TypeError Set object expected
        \\TypeError Map object expected
        \\TypeError WeakSet object expected
        \\a true
        \\
    );
}

test "BigInt literals past i32 in the immediate range equal computed values" {
    try helpers.expectPrints(
        \\const lits = [0x7fffffffn, 0x80000000n, 0xffffffffn, 4294967296n, 0x7fff_ffff_ffffn, 0x8000_0000_0000n, 0xffff_ffff_ffffn, -0x8000_0000_0000n, -0x8000_0000_0001n, 0o7777777777777n, 0b1_0000_0000_0000_0000_0000_0000_0000_0000n];
        \\const made = [2n**31n-1n, 2n**31n, 2n**32n-1n, 2n**32n, 2n**47n-1n, 2n**47n, 2n**48n-1n, -(2n**47n), -(2n**47n)-1n, 8n**13n-1n, 2n**32n];
        \\print(lits.every((v, i) => v === made[i] && typeof v === "bigint"));
        \\print(lits.map(String).join());
        \\let x = 1n; for (let i = 0; i < 100; i++) x = (x * 3n + 1n) & 0xffffffffn; print(x);
        \\print(0xffffffffn + 1n, -0x8000_0000_0000n - 1n, 0x7fff_ffff_ffffn * 2n, new Map([[0xffffffffn, "k"]]).get(2n**32n-1n));
        \\
    ,
        \\true
        \\2147483647,2147483648,4294967295,4294967296,140737488355327,140737488355328,281474976710655,-140737488355328,-140737488355329,549755813887,4294967296
        \\3067354553n
        \\4294967296n -140737488355329n 281474976710654n k
        \\
    );
}

test "binary operators on two BigInts keep every error and edge result" {
    try helpers.expectPrints(
        \\const big = 2n ** 100n;
        \\const tryIt = (f) => { try { print(String(f())); } catch (e) { print(e.name + ": " + e.message); } };
        \\tryIt(() => big / 0n); tryIt(() => big % 0n); tryIt(() => big >>> 1n); tryIt(() => big ** -1n); tryIt(() => 1n >>> 1n);
        \\tryIt(() => big ** 2n); tryIt(() => big << 3n); tryIt(() => big >> 99n); tryIt(() => -big >> 200n); tryIt(() => big - big); tryIt(() => big & -big); tryIt(() => big | 1n); tryIt(() => big ^ big); tryIt(() => -big / 3n); tryIt(() => -big % 7n); tryIt(() => big + 1);
        \\
    ,
        \\RangeError: BigInt division by zero
        \\RangeError: BigInt division by zero
        \\TypeError: bigint operands are forbidden for >>>
        \\RangeError: BigInt negative exponent
        \\TypeError: bigint operands are forbidden for >>>
        \\1606938044258990275541962092341162602522202993782792835301376
        \\10141204801825835211973625643008
        \\2
        \\-1
        \\0
        \\1267650600228229401496703205376
        \\1267650600228229401496703205377
        \\0
        \\-422550200076076467165567735125
        \\-2
        \\TypeError: cannot convert bigint to number
        \\
    );
}

test "BigInt plus a short addend agrees on the stack path and past it" {
    try helpers.expectPrints(
        \\const P = 2n ** 256n - 1n; const H = 2n ** 5000n - 1n;
        \\print(String(P + 1n), String(1n + P), String(-P + 1n), String(P - 1n), String(5n + -P));
        \\print(String((H + 1n) === 2n ** 5000n), String((7n + H) % 1000n), String((H + 0n) === H), String(-H + 3n === -(H - 3n)));
        \\print(String(2n ** 64n + 1n), String(-(2n ** 64n) + 1n), String(2n ** 63n + 2n ** 63n), String((2n ** 47n - 1n) + 1n));
        \\
    ,
        \\115792089237316195423570985008687907853269984665640564039457584007913129639936 115792089237316195423570985008687907853269984665640564039457584007913129639936 -115792089237316195423570985008687907853269984665640564039457584007913129639934 115792089237316195423570985008687907853269984665640564039457584007913129639934 -115792089237316195423570985008687907853269984665640564039457584007913129639930
        \\true 382 true true
        \\18446744073709551617 -18446744073709551615 18446744073709551616 140737488355328
        \\
    );
}

test "short BigInt operator arms overflow, throw and coerce like the cold path" {
    try helpers.expectPrints(
        \\const M = 2n ** 47n - 1n, m = -(2n ** 47n), t = (f) => { try { return String(f()); } catch (e) { return e.name + ": " + e.message; } };
        \\print([t(() => M + 1n), t(() => m - 1n), t(() => M * 2n), t(() => m * -1n), t(() => M - m), t(() => 1n + 2n)].join(" "));
        \\print([t(() => 7n / 0n), t(() => 7n % 0n), t(() => -7n / 2n), t(() => -7n % 2n), t(() => m / -1n), t(() => 7n ** 2n), t(() => 2n ** 60n)].join(" "));
        \\print([t(() => -6n & 5n), t(() => -6n | 5n), t(() => -6n ^ 5n), t(() => 5n << 3n), t(() => -5n >> 1n), t(() => 5n >>> 1n), t(() => 1n + 1), t(() => 3n * 1.5)].join(" "));
        \\let acc = 0n; for (let i = 0n; i < 200n; i++) acc = (acc * 31n + i) & 0xffffffffffffn; print(String(acc));
        \\
    ,
        \\140737488355328 -140737488355329 281474976710654 140737488355328 281474976710655 3
        \\RangeError: BigInt division by zero RangeError: BigInt division by zero -3 -1 140737488355328 49 1152921504606846976
        \\0 -1 -1 40 -3 TypeError: bigint operands are forbidden for >>> TypeError: cannot convert bigint to number TypeError: cannot convert bigint to number
        \\261015047067748
        \\
    );
}

test "Array subclass instances extend densely only past a clean prototype chain" {
    // An element write at `count` on an instance whose prototypes are plain
    // objects without indexed properties is a dense append; an indexed setter,
    // a read-only index, a Proxy or a typed array on the chain, or an index
    // added to a prototype later, must still be observed.
    try helpers.expectPrints(
        \\"use strict";
        \\class M extends Array { constructor(n) { super(n); for (let i = 0; i < n; i++) this[i] = i * 2; } }
        \\const m = new M(4);
        \\const out = [m.length, m.join(), m instanceof M, Array.isArray(m)];
        \\const seen = [];
        \\class S extends Array {}
        \\Object.defineProperty(S.prototype, "1", { set(v) { seen.push(v); }, configurable: true });
        \\const s = new S(); s[0] = "a"; s[1] = "b"; s[2] = "c";
        \\out.push(s.length, JSON.stringify(s), seen.join());
        \\class R extends Array {}
        \\Object.defineProperty(R.prototype, "0", { value: "ro", writable: false });
        \\const r = new R();
        \\let threw = false; try { r[0] = 1; } catch (e) { threw = e instanceof TypeError; }
        \\out.push(threw, r.length, Object.keys(r).length);
        \\const trapped = [];
        \\const P = new Proxy({}, { set(t, k, v, recv) { trapped.push(k); return Reflect.set(t, k, v, recv); } });
        \\Object.setPrototypeOf(P, Array.prototype);
        \\const viaProxy = []; Object.setPrototypeOf(viaProxy, P);
        \\viaProxy[0] = 1;
        \\out.push(trapped.join(), viaProxy.length);
        \\const ta = new Uint8Array(1); const overTa = []; Object.setPrototypeOf(overTa, ta);
        \\overTa[0] = 5; overTa[1] = 6;
        \\out.push(overTa.length, Object.keys(overTa).join(), ta[0]);
        \\class L extends Array {}
        \\const late = new L(); late[0] = 1;
        \\Object.defineProperty(L.prototype, "1", { set(v) { seen.push("late" + v); }, configurable: true });
        \\late[1] = 2; late.push(3);
        \\out.push(late.length, JSON.stringify(late), seen.join());
        \\class Q extends Array {}
        \\const q = new Q(); q.push(1, 2); q[2] = 3;
        \\out.push(q.length, q.join());
        \\print(out.join(" | "));
    ,
        \\4 | 0,2,4,6 | true | true | 3 | ["a",null,"c"] | b | true | 0 | 0 | 0 | 1 | 1 | 0 | 0 | 2 | [1,null] | b,late2,late3 | 3 | 1,2,3
        \\
    );
}

test "a double stored into a typed array element converts per element kind" {
    // Float kinds take the double straight from the inline arm; integer kinds
    // keep the ToInt / clamp converters; out-of-range and detached stores drop.
    try helpers.expectPrints(
        \\const out = [];
        \\function put(a, i, v) { a[i] = v; }
        \\for (const C of [Float64Array, Float32Array, Float16Array, Int8Array, Uint8ClampedArray, Uint32Array]) {
        \\  const a = new C(4);
        \\  for (let r = 0; r < 3; r++) { put(a, 0, 1.5); put(a, 1, -0); put(a, 2, NaN); put(a, 3, 1e40); put(a, 4, 2.5); put(a, -1, 3.5); }
        \\  out.push(C.name + ":" + Array.from(a, (x) => Object.is(x, -0) ? "-0" : String(x)).join(",") + ":" + a.length);
        \\}
        \\const buf = new ArrayBuffer(16); const d = new Float64Array(buf);
        \\put(d, 0, 0.25); const t = buf.transfer(); put(d, 0, 0.5);
        \\out.push(d.length, new Float64Array(t)[0]);
        \\print(out.join(" | "));
    ,
        \\Float64Array:1.5,-0,NaN,1e+40:4 | Float32Array:1.5,-0,NaN,Infinity:4 | Float16Array:1.5,-0,NaN,Infinity:4 | Int8Array:1,0,0,0:4 | Uint8ClampedArray:2,0,0,255:4 | Uint32Array:1,0,0,0:4 | 0 | 0.25
        \\
    );
}

test "super property reads keep accessor receivers, misses and error order" {
    // Data reads through `super` take the resident arm; getters (receiver =
    // this), Proxies on the chain, computed/symbol keys, a null home
    // prototype and an uninitialized derived `this` keep the full path.
    try helpers.expectPrints(
        \\const out = [];
        \\class A { m(x) { return "A" + x; } get g() { return "g:" + this.tag; } static s() { return "As"; } }
        \\A.prototype.data = 7;
        \\class B extends A {
        \\  constructor() { super(); this.tag = "b"; }
        \\  m(x) { return super.m(x) + "|" + super.g + "|" + super.data + "|" + super.missing + "|" + super[0] + "|" + super[Symbol.iterator]; }
        \\  static s() { return super.s() + "B"; }
        \\}
        \\const b = new B();
        \\for (let i = 0; i < 3; i++) out.push(b.m(i));
        \\out.push(B.s());
        \\A.prototype[0] = "zero";
        \\out.push(b.m(9));
        \\const lit = { __proto__: { hi() { return "proto-hi"; } }, hi() { return super.hi() + "!"; } };
        \\out.push(lit.hi());
        \\const nul = { __proto__: null, f() { return super.x; } };
        \\Object.setPrototypeOf(nul, null);
        \\try { nul.f(); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
        \\class C extends A { constructor() { let r; try { r = super.m(1); } catch (e) { r = e.constructor.name; } super(); out.push(r); } }
        \\new C();
        \\const trapped = [];
        \\const P = new Proxy({ v: 5 }, { get(t, k, r) { trapped.push(String(k)); return Reflect.get(t, k, r); } });
        \\const viaProxy = { __proto__: P, f() { return super.v; } };
        \\out.push(viaProxy.f(), trapped.join());
        \\print(out.join(" ; "));
    ,
        \\A0|g:b|7|undefined|undefined|undefined ; A1|g:b|7|undefined|undefined|undefined ; A2|g:b|7|undefined|undefined|undefined ; AsB ; A9|g:b|7|undefined|zero|undefined ; proto-hi! ; TypeError ; ReferenceError ; 5 ; v
        \\
    );
}

test "bytecode getters entered through the leaf call arms keep this, captures and errors" {
    // Accessor reads now push a bytecode getter the way a zero-argument
    // method call does: static and captured-state getters, sloppy vs strict
    // `this` on a primitive, a throwing getter and unbounded recursion. A
    // fresh engine: the script installs getters on String.prototype.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\let captured = 3;
        \\class S { static get v() { return this.name; } static get c() { return captured; } }
        \\const plain = { get w() { return 42; }, get t() { return this === plain; } };
        \\Object.defineProperty(String.prototype, "sloppyThis", { get: function () { return typeof this; }, configurable: true });
        \\Object.defineProperty(String.prototype, "strictThis", { get: function () { "use strict"; return typeof this; }, configurable: true });
        \\const thrower = { get x() { throw new RangeError("boom"); } };
        \\const deep = { get d() { return this.d; } };
        \\for (let i = 0; i < 3; i++) {
        \\  captured = i;
        \\  out.push(S.v + S.c + plain.w + plain.t + "abc".sloppyThis + "abc".strictThis);
        \\  try { thrower.x; } catch (e) { out.push(e.name + ":" + e.message); }
        \\}
        \\try { deep.d; } catch (e) { out.push(e.name); }
        \\print(out.join(" ; "));
    ,
        \\S042trueobjectstring ; RangeError:boom ; S142trueobjectstring ; RangeError:boom ; S242trueobjectstring ; RangeError:boom ; InternalError
        \\
    );
}

test "inferred function names agree whether fclosure fuses its set_name or not" {
    // A string-atom inferred name is installed at closure birth; symbol,
    // numeric and computed names keep the runtime set_name; an own name
    // wins either way. The descriptor and key set must not change.
    try helpers.expectPrints(
        \\const out = [];
        \\const sym = Symbol("desc");
        \\for (let i = 0; i < 3; i++) {
        \\  const f = () => i;
        \\  const g = function () {};
        \\  const h = function named() {};
        \\  const o = { m: () => 1, [sym]: () => 2, 5: function () {}, ["comp" + i]: () => 3 };
        \\  let a; a = () => 4;
        \\  const [d = () => 5] = [];
        \\  const cls = class {};
        \\  out.push([f.name, g.name, h.name, o.m.name, o[sym].name, o[5].name, o["comp" + i].name, a.name, d.name, cls.name].join(","));
        \\  out.push(JSON.stringify(Object.getOwnPropertyDescriptor(f, "name")), Object.keys(f).length, f());
        \\}
        \\print(out.join(" ; "));
    ,
        \\f,g,named,m,[desc],5,comp0,a,d,cls ; {"value":"f","writable":false,"enumerable":false,"configurable":true} ; 0 ; 0 ; f,g,named,m,[desc],5,comp1,a,d,cls ; {"value":"f","writable":false,"enumerable":false,"configurable":true} ; 0 ; 1 ; f,g,named,m,[desc],5,comp2,a,d,cls ; {"value":"f","writable":false,"enumerable":false,"configurable":true} ; 0 ; 2
        \\
    );
}

test "regexp replace resets a writable lastIndex in place and still rejects a read-only one" {
    try helpers.expectPrints(
        \\"use strict";
        \\const out = [];
        \\const re = /-/g; re.lastIndex = 5;
        \\out.push("a-b-c".replace(re, "+"), re.lastIndex);
        \\const ro = /-/g; Object.defineProperty(ro, "lastIndex", { writable: false, value: 3 });
        \\try { "a-b".replace(ro, "+"); out.push("no throw"); } catch (e) { out.push(e.constructor.name, ro.lastIndex); }
        \\const st = /-/y; st.lastIndex = 1; out.push("a-b-c".replace(st, "+"), st.lastIndex);
        \\for (let i = 0; i < 3; i++) out.push("x-y".replace(/-/g, "_"));
        \\print(out.join(" | "));
    ,
        \\a+b+c | 0 | TypeError | 3 | a+b-c | 2 | x_y | x_y | x_y
        \\
    );
}

test "Array.prototype.join of flat Latin-1 strings matches the general join" {
    // One-allocation Latin-1 join versus the transcoding path: empty and
    // non-ASCII Latin-1 elements, non-ASCII separators, nullish, numeric,
    // hole, UTF-16 and rope elements.
    try helpers.expectPrints(
        \\const out = [];
        \\const words = ["alpha", "", "é-latin", "x"];
        \\out.push(words.join(), words.join(""), words.join(" | "), words.join("é"), words.join("→"));
        \\out.push(["a", null, undefined, "b"].join("-"), ["a", 1, 2.5, true, "b"].join("-"));
        \\const holey = ["a", , "c"]; out.push(holey.join("+"), holey.length);
        \\out.push(["ascii", "日本"].join("/"), [].join(), ["solo"].join(","), ["", ""].join(""), ["", ""].join(","));
        \\let r = "ro"; for (let i = 0; i < 3; i++) r += "pe" + i;
        \\out.push(["head", r, "tail"].join(":"));
        \\const big = Array.from({ length: 300 }, (_, i) => "w" + i); const j = big.join(",");
        \\out.push(j.length, j.slice(0, 12), j.slice(-8));
        \\print(out.join(" ; "));
    ,
        \\alpha,,é-latin,x ; alphaé-latinx ; alpha |  | é-latin | x ; alphaééé-latinéx ; alpha→→é-latin→x ; a---b ; a-1-2.5-true-b ; a++c ; 3 ; ascii/日本 ;  ; solo ;  ; , ; head:rope0pe1pe2:tail ; 1389 ; w0,w1,w2,w3, ; 298,w299
        \\
    );
}

test "singleton string join preserves code units and observes separator conversion" {
    try helpers.expectPrints(
        \\const a = ["before"];
        \\const sep = { toString() { a[0] = "after"; return ","; } };
        \\print(a.join(sep));
        \\try { a.join(Symbol()); } catch (e) { print(e.name); }
        \\const lone = String.fromCharCode(0xd800);
        \\const rope = "wide".repeat(48) + lone;
        \\print([rope].join("→") === rope, [lone].join(undefined).charCodeAt(0));
    ,
        \\after
        \\TypeError
        \\true 55296
        \\
    );
}

test "computed string keys that were never interned read like interned ones" {
    // An uninterned ASCII key is looked up without interning and used only
    // for a data answer; getters, Proxies, index-like and non-ASCII spellings
    // and canonical numeric keys on typed arrays keep the full path.
    try helpers.expectPrints(
        \\const out = [];
        \\const o = { key1: 10, ["ké"]: "nonascii", get gk() { return "getter:" + this.key1; } };
        \\Object.setPrototypeOf(o, { inherited: "proto" });
        \\const arr = ["a", "b", "c"]; arr.extra = "x";
        \\const ta = new Float64Array(2); ta[0] = 1.5;
        \\const seen = [];
        \\const px = new Proxy({ pk: 1 }, { get(t, k) { seen.push(k); return Reflect.get(t, k); } });
        \\for (let i = 0; i < 3; i++) {
        \\  const n = "" + (i + 1);
        \\  out.push(o["key" + n], o["key" + (i + 5)], o["g" + "k"], o["k" + "é"], o["inher" + "ited"], o["miss" + i]);
        \\  out.push(arr["" + i], arr["ext" + "ra"], arr["len" + "gth"], ({ 5: "five" })["" + 5], ta["" + 0], ta["0" + 5], ta["-" + "0"]);
        \\  out.push(px["p" + "k"]);
        \\}
        \\out.push(seen.join());
        \\print(out.map(String).join(","));
    ,
        \\10,undefined,getter:10,nonascii,proto,undefined,a,x,3,five,1.5,undefined,undefined,1,undefined,undefined,getter:10,nonascii,proto,undefined,b,x,3,five,1.5,undefined,undefined,1,undefined,undefined,getter:10,nonascii,proto,undefined,c,x,3,five,1.5,undefined,undefined,1,pk,pk,pk
        \\
    );
}

test "computed string reads follow descriptor and prototype changes" {
    try helpers.expectPrintsFresh(
        \\function read(o) { return o[" member ".match(/\w+/)[0]] }
        \\let hits = 0;
        \\const proto = { get member() { ++hits; return this.base } };
        \\const o = Object.assign(Object.create(proto), {base: 100});
        \\Object.defineProperty(o, "member", {configurable: true, value: 1});
        \\print(read(o));
        \\Object.defineProperty(o, "member", {configurable: true, get() { ++hits; return this.base + 2 }});
        \\print(read(o));
        \\delete o.member;
        \\print(read(o), hits);
        \\Object.setPrototypeOf(o, new Proxy(proto, { get(t,k,r) { ++hits; return Reflect.get(t,k,r) }}));
        \\print(read(o), hits);
        \\Object.setPrototypeOf(o, null);
        \\print(read(o));
    ,
        \\1
        \\102
        \\100 2
        \\100 4
        \\undefined
        \\
    );
}

test "computed string-key writes with uninterned keys keep set semantics" {
    // Existing own writable slots take the direct store; adds, setters,
    // read-only and frozen targets, Proxy traps and Array length keep [[Set]].
    try helpers.expectPrints(
        \\"use strict";
        \\const out = [];
        \\const log = [];
        \\const o = { k1: 0, set sk(v) { log.push("set:" + v); } };
        \\Object.defineProperty(o, "ro", { value: 1, writable: false });
        \\const frozen = Object.freeze({ f1: 1 });
        \\const px = new Proxy({ p1: 0 }, { set(t, k, v) { log.push("trap:" + k); t[k] = v; return true; } });
        \\const arr = [1, 2, 3, 4];
        \\for (let i = 0; i < 3; i++) {
        \\  o["k" + 1] = i; o["new" + i] = i; o["s" + "k"] = i;
        \\  try { o["r" + "o"] = 5; } catch (e) { log.push(e.constructor.name); }
        \\  try { frozen["f" + 1] = 9; } catch (e) { log.push("frozen:" + e.constructor.name); }
        \\  px["p" + 1] = i;
        \\}
        \\arr["len" + "gth"] = 2;
        \\out.push(o.k1, o.new0, o.new2, o.ro, frozen.f1, JSON.stringify(arr), log.join(" "));
        \\print(out.join(" | "));
    ,
        \\2 | 0 | 2 | 1 | 1 | [1,2] | set:0 TypeError frozen:TypeError trap:p1 set:1 TypeError frozen:TypeError trap:p1 set:2 TypeError frozen:TypeError trap:p1
        \\
    );
}

test "sort finishes an already ascending array in one scan and keeps stability and errors" {
    // The ordered pre-scan calls the comparator n - 1 times on sorted input;
    // reversed, tied, default-string, holey and throwing sorts are unchanged.
    try helpers.expectPrints(
        \\const out = [];
        \\const sorted = Array.from({ length: 50 }, (_, i) => i);
        \\let calls = 0; sorted.sort((a, b) => { calls++; return a - b; }); out.push(calls, sorted[0], sorted[49]);
        \\const rev = Array.from({ length: 20 }, (_, i) => 20 - i); rev.sort((a, b) => a - b); out.push(rev.join());
        \\const ties = [{ k: 1, t: "a" }, { k: 0, t: "b" }, { k: 1, t: "c" }, { k: 0, t: "d" }];
        \\ties.sort((x, y) => x.k - y.k); out.push(ties.map((e) => e.t).join(""));
        \\const eq = [{ t: 1 }, { t: 2 }, { t: 3 }]; eq.sort(() => 0); out.push(eq.map((e) => e.t).join(""));
        \\out.push([10, 9, 1, 2].sort().join(), [1, 2, 10].sort().join(), ["b", "a", "c"].sort().join());
        \\const holes = [3, undefined, , 1, 2]; holes.sort((a, b) => a - b); out.push(JSON.stringify(holes), holes.length, 2 in holes, 4 in holes);
        \\const boom = [1, 2, 3, 0];
        \\try { boom.sort((a, b) => { if (b === 0) throw new Error("x"); return a - b; }); } catch (e) { out.push("threw", boom.join()); }
        \\const mixed = [1, 5, 2, 8, 3]; mixed.sort((a, b) => a - b); out.push(mixed.join());
        \\print(out.join(" | "));
    ,
        \\49 | 0 | 49 | 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20 | bdac | 123 | 1,10,2,9 | 1,10,2 | a,b,c | [1,2,3,null,null] | 5 | true | false | threw | 1,2,3,0 | 1,2,3,5,8
        \\
    );
}

test "rest parameters built by the resident rest handler match the cold path" {
    try helpers.expectPrints(
        \\const out = [];
        \\function a(...r) { return r; }
        \\function b(x, y, ...r) { return [x, y, r]; }
        \\function c(x, ...r) { r.push("p"); return [arguments.length, arguments[1], r]; }
        \\const d = (...r) => r.length;
        \\function* g(...r) { yield r.join("+"); }
        \\function e(x = 1, ...r) { return [x, r]; }
        \\for (let i = 0; i < 2; i++) {
        \\  out.push(JSON.stringify(a()), JSON.stringify(a(1, 2, 3)), JSON.stringify(b(1)), JSON.stringify(b(1, 2, 3, 4)));
        \\  out.push(JSON.stringify(c(1, 2, 3)), d(1, 2), g(4, 5).next().value, JSON.stringify(e(undefined, 7)));
        \\  out.push(Object.getPrototypeOf(a(1)) === Array.prototype, Array.isArray(a()), a(1, 2) !== a(1, 2));
        \\}
        \\print(out.join(" | "));
    ,
        \\[] | [1,2,3] | [1,null,[]] | [1,2,[3,4]] | [3,2,[2,3,"p"]] | 2 | 4+5 | [1,[7]] | true | true | true | [] | [1,2,3] | [1,null,[]] | [1,2,[3,4]] | [3,2,[2,3,"p"]] | 2 | 4+5 | [1,[7]] | true | true | true
        \\
    );
}

test "an uncached property read leaves dormant property sites unallocated" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const source = "function probe(o, takeFirst) { if (takeFirst) {" ++
        repeat("o.first;", 255) ++ "} return o.last; }";
    _ = try js.eval(source);
    const function = try common.globalFunctionBytecode(&js, "probe");
    try std.testing.expectEqual(@as(u16, 255), function.propSiteCount());
    _ = try js.eval("var receiver = { first: 1, last: 42 };");
    _ = try js.eval("if (probe(receiver, false) !== 42) throw Error();");
    try std.testing.expect(function.propSiteCache(0) == null);
    _ = try js.eval("if (probe(receiver, true) !== 42) throw Error();");
    try std.testing.expect(function.propSiteCache(0) != null);
}

test "two-link prototype data sites follow shadowing, replacement and prototype swaps" {
    // A base-class method read on a subclass instance is cached two links
    // up; a shadow on the first link, a replaced or deleted slot on the
    // second, setPrototypeOf on the first link, an own property, mixed
    // receivers, Array subclasses and a lazily installed builtin all stay
    // observable. A fresh engine: the script patches Object.prototype.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\class Base { m() { return "base"; } get g() { return "getter"; } }
        \\Base.prototype.data = 1;
        \\class Mid extends Base {}
        \\class Leaf extends Mid {}
        \\function call(o) { return o.m(); }
        \\function read(o) { return o.data; }
        \\function readG(o) { return o.g; }
        \\const mid = new Mid();
        \\for (let i = 0; i < 3; i++) out.push(call(mid), read(mid), readG(mid));
        \\Mid.prototype.m = function () { return "mid-shadow"; };
        \\out.push(call(mid));
        \\delete Mid.prototype.m;
        \\out.push(call(mid));
        \\Base.prototype.m = function () { return "base2"; };
        \\out.push(call(mid));
        \\Object.setPrototypeOf(Mid.prototype, { m() { return "swapped"; }, data: 2 });
        \\out.push(call(mid), read(mid));
        \\Object.setPrototypeOf(Mid.prototype, Base.prototype);
        \\out.push(call(mid), read(mid));
        \\delete Base.prototype.data;
        \\out.push(read(mid));
        \\Base.prototype.data = 3;
        \\mid.data = "own";
        \\out.push(read(mid), read(new Mid()));
        \\const leaf = new Leaf();
        \\for (let i = 0; i < 2; i++) out.push(call(leaf), call(mid), call({ m() { return "plain"; } }));
        \\class A2 extends Array { sum() { return this.reduce((a, b) => a + b, 0); } }
        \\class B2 extends A2 {}
        \\const b2 = B2.from([1, 2, 3]);
        \\function sum(x) { return x.sum(); }
        \\for (let i = 0; i < 2; i++) out.push(sum(b2));
        \\class H {}
        \\const h = new H(); h.own = 1;
        \\function hop(o) { return o.hasOwnProperty("own"); }
        \\for (let i = 0; i < 3; i++) out.push(hop(h));
        \\Object.prototype.hasOwnProperty = function () { return "patched"; };
        \\out.push(hop(h));
        \\print(out.join(","));
    ,
        \\base,1,getter,base,1,getter,base,1,getter,mid-shadow,base,base2,swapped,2,base2,1,,own,3,base2,base2,plain,base2,base2,plain,6,6,true,true,true,patched
        \\
    );
}

test "property adds through the cached-transition fast append keep order, attributes and errors" {
    try helpers.expectPrints(
        \\"use strict";
        \\const out = [];
        \\function P(a) { this.x = a; this.y = a + 1; this.z = a + 2; }
        \\for (let i = 0; i < 3; i++) {
        \\  const p = new P(i);
        \\  out.push(Object.keys(p).join(""), p.x + p.y + p.z);
        \\  const o = {}; o.b = 1; o.a = 2; o[2] = "idx"; o.c = 3;
        \\  out.push(Object.keys(o).join(""), JSON.stringify(Object.getOwnPropertyDescriptor(o, "a")));
        \\  delete o.a; o.a = 4; out.push(Object.keys(o).join(""));
        \\  const f = Object.freeze({ k: 1 });
        \\  try { f.n = 1; } catch (e) { out.push(e.constructor.name); }
        \\  const ne = Object.preventExtensions({});
        \\  try { ne.q = 1; } catch (e) { out.push("ne:" + e.constructor.name); }
        \\  const many = {}; for (let j = 0; j < 20; j++) many["p" + j] = j; out.push(Object.keys(many).length, many.p19);
        \\}
        \\print(out.join(" | "));
    ,
        \\xyz | 3 | 2bac | {"value":2,"writable":true,"enumerable":true,"configurable":true} | 2bca | TypeError | ne:TypeError | 20 | 19 | xyz | 6 | 2bac | {"value":2,"writable":true,"enumerable":true,"configurable":true} | 2bca | TypeError | ne:TypeError | 20 | 19 | xyz | 9 | 2bac | {"value":2,"writable":true,"enumerable":true,"configurable":true} | 2bca | TypeError | ne:TypeError | 20 | 19
        \\
    );
}

test "zero-argument strict and sloppy methods share the warm leaf push and keep this" {
    // A fresh engine: the script installs methods on String/Number prototypes.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\class K { constructor(v) { this.v = v; } get0() { return this.v; } self() { return this; } }
        \\String.prototype.strictSelf = function () { "use strict"; return typeof this; };
        \\String.prototype.sloppySelf = function () { return typeof this; };
        \\Number.prototype.strictId = function () { "use strict"; return this; };
        \\const k = new K(7);
        \\for (let i = 0; i < 3; i++) {
        \\  out.push(k.get0(), k.self() === k, "s".strictSelf(), "s".sloppySelf(), (5).strictId() === 5, typeof (5).strictId());
        \\  const o = { m() { "use strict"; return this === o; }, n() { return this.m(); } };
        \\  out.push(o.m(), o.n());
        \\}
        \\print(out.join(","));
    ,
        \\7,true,string,object,true,number,true,true,7,true,string,object,true,number,true,true,7,true,string,object,true,number,true,true
        \\
    );
}

test "capture-leaf methods and getters on the warm push keep captured state and this" {
    // A fresh engine: the script installs a method on String.prototype.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\let k = 1;
        \\const o = { m() { return k + 1; }, get g() { return k * 10; }, s() { "use strict"; return [k, typeof this]; } };
        \\String.prototype.capSloppy = function () { return typeof this + k; };
        \\for (let i = 0; i < 3; i++) { k = i; out.push(o.m(), o.g, o.s().join(":"), "x".capSloppy()); }
        \\function make(v) { return { get() { return v; }, bump() { v++; return v; } }; }
        \\const a = make(5), b = make(50);
        \\out.push(a.get(), b.get(), a.bump(), b.bump(), a.get(), b.get());
        \\print(out.join(","));
    ,
        \\1,0,0:object,object0,2,10,1:object,object1,3,20,2:object,object2,5,50,6,51,6,51
        \\
    );
}

test "Reflect.set with a trapless Proxy receiver forwards to the target and keeps trap calls" {
    // A receiver Proxy with no getOwnPropertyDescriptor/defineProperty trap
    // is skipped for the descriptor steps; own, inherited and revoked
    // handlers, nested proxies, read-only and non-extensible targets keep
    // their observable behaviour.
    try helpers.expectPrints(
        \\"use strict";
        \\const out = [];
        \\const log = [];
        \\function reactive(t, extra) {
        \\  return new Proxy(t, Object.assign({ set(tt, k, v, r) { log.push("set:" + String(k)); return Reflect.set(tt, k, v, r); } }, extra));
        \\}
        \\const p = reactive({ a: 1 });
        \\p.a = 2; p.b = 3;
        \\out.push(JSON.stringify(p), JSON.stringify(Object.getOwnPropertyDescriptor(p, "b")));
        \\const arr = reactive([1, 2, 3]); arr.unshift(0); arr.push(9);
        \\out.push(JSON.stringify(arr), arr.length);
        \\const withDef = reactive({ a: 1 }, { defineProperty(t, k, d) { log.push("def:" + k + ":" + JSON.stringify(d)); return Reflect.defineProperty(t, k, d); } });
        \\withDef.a = 5; withDef.n = 6; out.push(JSON.stringify(withDef));
        \\const withGopd = reactive({ a: 1 }, { getOwnPropertyDescriptor(t, k) { log.push("gopd:" + k); return Reflect.getOwnPropertyDescriptor(t, k); } });
        \\withGopd.a = 7; out.push(withGopd.a);
        \\const inherited = new Proxy({ q: 1 }, Object.create({ defineProperty(t, k, d) { log.push("inh:" + k); return Reflect.defineProperty(t, k, d); } }, { set: { value(t, k, v, r) { return Reflect.set(t, k, v, r); } } }));
        \\inherited.q = 2; out.push(inherited.q);
        \\const inner = new Proxy({ z: 1 }, {}); const outer = reactive(inner); outer.z = 4; outer.w = 5; out.push(JSON.stringify(inner));
        \\const ro = {}; Object.defineProperty(ro, "c", { value: 1, writable: false, configurable: true });
        \\const pro = reactive(ro); try { pro.c = 2; out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
        \\const frozen = reactive(Object.preventExtensions({ f: 1 })); frozen.f = 2;
        \\try { frozen.g = 1; out.push("no throw"); } catch (e) { out.push("ne:" + e.constructor.name); }
        \\out.push(frozen.f);
        \\const r = Proxy.revocable({}, {}); const viaRevoked = { set x(v) {} };
        \\try { Reflect.set({ y: 1 }, "y", 2, r.proxy); r.revoke(); Reflect.set({ y: 1 }, "y", 3, r.proxy); out.push("no throw"); } catch (e) { out.push("rev:" + e.constructor.name); }
        \\out.push(log.join(" "));
        \\print(out.join(" | "));
    ,
        \\{"a":2,"b":3} | {"value":3,"writable":true,"enumerable":true,"configurable":true} | [0,1,2,3,9] | 5 | {"a":5,"n":6} | 7 | 2 | {"z":4,"w":5} | TypeError | ne:TypeError | 2 | rev:TypeError | set:a set:b set:3 set:2 set:1 set:0 set:length set:4 set:length set:a def:a:{"value":5} set:n def:n:{"value":6,"writable":true,"enumerable":true,"configurable":true} set:a gopd:a inh:q set:z set:w set:c set:f set:g
        \\
    );
}

test "for-of over built-in Array, Map and Set iterators on the resident step keeps semantics" {
    // A fresh engine: the script replaces and restores the intrinsic
    // %ArrayIteratorPrototype%.next and %SetIteratorPrototype%.next.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const a = [1, 2, 3]; let s = ""; for (const v of a) s += v; for (const k of a.keys()) s += "k" + k; out.push(s);
        \\const set = new Set([1, 2, 3]); s = ""; for (const v of set) { s += v; if (v === 1) { set.delete(2); set.add(4); } } out.push(s);
        \\const map = new Map([["a", 1], ["b", 2], ["c", 3]]); s = "";
        \\for (const k of map.keys()) { s += k; if (k === "a") map.delete("b"); } for (const v of map.values()) s += v; for (const [k, v] of map) s += k + v; out.push(s);
        \\const m2 = new Map([[1, 1], [2, 2]]); s = ""; for (const k of m2.keys()) { s += k; m2.clear(); } out.push(s, m2.size);
        \\const grow = [1, 2]; s = ""; for (const v of grow) { s += v; if (grow.length < 4) grow.push(v * 10); } out.push(s);
        \\const holes = [1, , 3]; s = ""; for (const v of holes) s += String(v); out.push(s);
        \\let br = ""; for (const v of new Set([7, 8, 9])) { br += v; if (v === 8) break; } out.push(br);
        \\const ArrayIterProto = Object.getPrototypeOf([][Symbol.iterator]());
        \\const origNext = ArrayIterProto.next; let calls = 0;
        \\ArrayIterProto.next = function () { calls++; return origNext.call(this); };
        \\s = ""; for (const v of [5, 6]) s += v; ArrayIterProto.next = origNext; out.push(s, calls);
        \\const SetIterProto = Object.getPrototypeOf(new Set()[Symbol.iterator]());
        \\const origSetNext = SetIterProto.next; let scalls = 0;
        \\SetIterProto.next = function () { scalls++; return origSetNext.call(this); };
        \\s = ""; for (const v of new Set([1, 2])) s += v; SetIterProto.next = origSetNext; out.push(s, scalls);
        \\print(out.join(" | "));
    ,
        \\123k0k1k2 | 134 | ac13a1c3 | 1 | 0 | 121020 | 1undefined3 | 78 | 56 | 3 | 12 | 3
        \\
    );
}

test "private methods read the home-object brand directly and keep brand errors" {
    try helpers.expectPrints(
        \\const out = [];
        \\class C {
        \\  #x = 0; #inc() { return ++this.#x; } run() { return this.#inc(); }
        \\  static #s() { return "static"; } static callS() { return C.#s(); }
        \\  get #g() { return this.#x * 10; } readG() { return this.#g; }
        \\  static has(o) { return #inc in o; }
        \\  callOn(o) { return this.#inc.call(o); }
        \\}
        \\class D extends C { more() { return this.run() + 100; } }
        \\const c = new C(), d = new D();
        \\for (let i = 0; i < 3; i++) out.push(c.run(), d.more(), c.readG(), C.callS(), C.has(c), C.has({}), C.has(d));
        \\try { c.callOn({}); } catch (e) { out.push(e.constructor.name); }
        \\try { C.prototype.run.call({}); } catch (e) { out.push(e.constructor.name); }
        \\print(out.join(","));
    ,
        \\1,101,10,static,true,false,true,2,102,20,static,true,false,true,3,103,30,static,true,false,true,TypeError,TypeError
        \\
    );
}

test "ArraySpeciesCreate's slot probe agrees with the descriptor path" {
    // A fresh engine: the script swaps Array.prototype.constructor and
    // Array[Symbol.species] and restores them.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\out.push([1, 2].map((x) => x * 2).constructor === Array);
        \\class Sub extends Array {}
        \\const sub = Sub.from([1, 2, 3]);
        \\out.push(sub.map((x) => x).constructor === Sub, sub.filter(() => true) instanceof Sub, sub.slice(1).constructor.name);
        \\const own = [1, 2]; own.constructor = { [Symbol.species]: function (n) { out.push("own-species:" + n); return {}; } };
        \\own.map((x) => x);
        \\const savedCtor = Array.prototype.constructor;
        \\Array.prototype.constructor = Object; out.push(JSON.stringify([1].map((x) => x)));
        \\Array.prototype.constructor = savedCtor;
        \\const savedSpecies = Object.getOwnPropertyDescriptor(Array, Symbol.species);
        \\Object.defineProperty(Array, Symbol.species, { get() { return function (n) { out.push("species:" + n); return {}; }; }, configurable: true });
        \\[1, 2, 3].map((x) => x);
        \\Object.defineProperty(Array, Symbol.species, savedSpecies);
        \\out.push([1, 2].concat([3]).constructor === Array, [5, 6].map((x) => x + 1).join());
        \\print(out.join(","));
    ,
        \\true,true,true,Sub,own-species:2,[1],species:3,true,6,7
        \\
    );
}

test "Array.from appends densely only where CreateDataPropertyOrThrow is an append" {
    try helpers.expectPrints(
        \\const out = [];
        \\const m = new Map([[1, "a"], [2, "b"]]);
        \\out.push(JSON.stringify(Array.from(m.values())), JSON.stringify(Array.from(m)), JSON.stringify(Array.from(m.keys(), (k, i) => k * 10 + i)));
        \\out.push(JSON.stringify(Array.from(new Set([3, 4]))), Array.from("héllo").join("|"), JSON.stringify(Array.from({ length: 3 }, (_, i) => i * i)));
        \\function* g() { yield 1; yield 2; }
        \\out.push(JSON.stringify(Array.from(g())));
        \\class Sub extends Array {}
        \\const s = Sub.from(new Set([1, 2])); out.push(s instanceof Sub, s.length, JSON.stringify(s));
        \\let defined = [];
        \\class Odd { constructor() { return new Proxy([], { defineProperty(t, k, d) { defined.push(k); return Reflect.defineProperty(t, k, d); } }); } }
        \\const odd = Array.from.call(Odd, new Set([7, 8])); out.push(defined.join(","), odd.length);
        \\const big = Array.from(new Set(Array.from({ length: 200 }, (_, i) => i))); out.push(big.length, big[199]);
        \\try { Array.from({ [Symbol.iterator]() { return { next() { throw new Error("boom"); } }; } }); } catch (e) { out.push(e.message); }
        \\print(out.join(" ; "));
    ,
        \\["a","b"] ; [[1,"a"],[2,"b"]] ; [10,21] ; [3,4] ; h|é|l|l|o ; [0,1,4] ; [1,2] ; true ; 2 ; [1,2] ; 0,1,length ; 2 ; 200 ; 199 ; boom
        \\
    );
}

test "Number.prototype.toString(radix) on the stack buffer matches the heap path" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (const v of [0, 255, -255, 2147483647, -2147483648, 4294967295, 1.5, -0.125, 0.1, 2 ** 53 + 2, 123.456, 1 / 3, NaN, Infinity])
        \\  for (const r of [2, 8, 16, 36]) out.push(v.toString(r));
        \\out.push((5e-324).toString(2).length, (0.1).toString(3).length);
        \\print(out.join(","));
    ,
        \\0,0,0,0,11111111,377,ff,73,-11111111,-377,-ff,-73,1111111111111111111111111111111,17777777777,7fffffff,zik0zj,-10000000000000000000000000000000,-20000000000,-80000000,-zik0zk,11111111111111111111111111111111,37777777777,ffffffff,1z141z3,1.1,1.4,1.8,1.i,-0.001,-0.1,-0.2,-0.4i,0.0001100110011001100110011001100110011001100110011001101,0.0631463146314631464,0.1999999999999a,0.3lllllllllm,100000000000000000000000000000000000000000000000000010,400000000000000002,20000000000002,2gosa7pa2gy,1111011.0111010010111100011010100111111011111001110111,173.3513615237574734,7b.74bc6a7ef9dc,3f.gez4w97ry,0.010101010101010101010101010101010101010101010101010101,0.252525252525252525,0.55555555555554,0.c,NaN,NaN,NaN,NaN,Infinity,Infinity,Infinity,Infinity,1076,36
        \\
    );
}

test "integer Number.prototype.toString(radix) edges" {
    try helpers.expectPrints(
        \\print([(-0).toString(2), (2**53-1).toString(36), (-(2**53-1)).toString(2).length, (2**53).toString(16), (12345).toString(7)].join(","))
    ,
        \\0,2gosa7pa2gv,54,20000000000000,50664
        \\
    );
}

test "flat and flatMap read dense sources and append densely with the same results" {
    // A fresh engine: the script sets and deletes Array.prototype[1].
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\out.push(JSON.stringify([[1, 2], [3, [4, [5]]], 6].flat()), JSON.stringify([[1, 2], [3, [4, [5]]], 6].flat(2)), JSON.stringify([1, [2, [3, [4]]]].flat(Infinity)));
        \\out.push(JSON.stringify([1, , 3, [4, , 6]].flat()), JSON.stringify([1, 2, 3].flatMap((x) => [x, x * 10])), JSON.stringify([1, 2].flatMap((x) => x)));
        \\const withGetter = [1, 2, 3]; Object.defineProperty(withGetter, 1, { get() { return "g"; } });
        \\out.push(JSON.stringify([withGetter].flat()));
        \\const mut = [1, 2, 3]; out.push(JSON.stringify(mut.flatMap((x, i, a) => { if (i === 0) a.pop(); return [x]; })));
        \\Array.prototype[1] = "proto"; out.push(JSON.stringify([[0, , 2]].flat())); delete Array.prototype[1];
        \\class Sub extends Array {} out.push(Sub.from([[1], [2]]).flat() instanceof Sub);
        \\const big = Array.from({ length: 100 }, (_, i) => [i, [i]]).flat(2); out.push(big.length, big[199]);
        \\print(out.join(" ; "));
    ,
        \\[1,2,3,[4,[5]],6] ; [1,2,3,4,[5],6] ; [1,2,3,4] ; [1,3,4,6] ; [1,10,2,20,3,30] ; [1,2] ; [1,"g",3] ; [1,2] ; [0,"proto",2] ; true ; 200 ; 99
        \\
    );
}

test "for-of over entries() builds each pair on the resident step with the same results" {
    try helpers.expectPrints(
        \\const out = [];
        \\const a = ["x", "y", "z"]; let s = "";
        \\for (const [i, v] of a.entries()) { s += i + v; if (i === 0) a.push("w"); }
        \\out.push(s);
        \\const m = new Map([["a", 1], ["b", 2]]); s = ""; for (const [k, v] of m.entries()) { s += k + v; if (k === "a") m.set("c", 3); } out.push(s);
        \\const st = new Set(["p", "q"]); s = ""; for (const e of st.entries()) s += JSON.stringify(e); out.push(s);
        \\const holey = [1, , 3]; s = ""; for (const e of holey.entries()) s += JSON.stringify(e); out.push(s);
        \\const pairs = [...[7, 8].entries()]; out.push(JSON.stringify(pairs), pairs[0] !== pairs[1]);
        \\let n = 0; for (const [i, v] of Array.from({ length: 1000 }, (_, k) => k).entries()) n += i + v; out.push(n);
        \\print(out.join(" ; "));
    ,
        \\0x1y2z3w ; a1b2c3 ; ["p","p"]["q","q"] ; [0,1][1,null][2,3] ; [[0,7],[1,8]] ; true ; 999000
        \\
    );
}

test "Object.fromEntries fast entry reads and plain defines keep CreateDataProperty semantics" {
    try helpers.expectPrints(
        \\const out = [];
        \\const sym = Symbol("s");
        \\const o = Object.fromEntries([["b", 1], ["a", 2], ["b", 3], [sym, 4], [2, "two"], ["1", "one"], ["__proto__", { evil: true }], ["short"]]);
        \\out.push(JSON.stringify(Object.keys(o)), o.b, o[sym], Object.getPrototypeOf(o) === Object.prototype, JSON.stringify(Object.getOwnPropertyDescriptor(o, "__proto__").value), o.short);
        \\out.push(JSON.stringify(Object.fromEntries(new Map([["x", 1], ["y", 2]]))));
        \\function* g() { yield ["k", "v"]; yield { 0: "gk", get 1() { return "gv"; } }; }
        \\out.push(JSON.stringify(Object.fromEntries(g())));
        \\try { Object.fromEntries([1]); } catch (e) { out.push(e.constructor.name); }
        \\const shadow = ["s0", "s1"]; Object.defineProperty(shadow, 1, { get() { return "getter"; } });
        \\out.push(JSON.stringify(Object.fromEntries([shadow])));
        \\print(out.join(" ; "));
    ,
        \\["1","2","b","a","__proto__","short"] ; 3 ; 4 ; true ; {"evil":true} ;  ; {"x":1,"y":2} ; {"k":"v","gk":"gv"} ; TypeError ; {"s0":"getter"}
        \\
    );
}

test "indexed updates on arrays and typed arrays take the keep-key read and keep semantics" {
    try helpers.expectPrints(
        \\const out = [];
        \\const u8 = new Uint8Array([254, 1]); u8[0]++; u8[0]++; u8[1] += 300; out.push(u8.join());
        \\const f32 = new Float32Array([0.1]); f32[0] += 0.2; f32[0] *= 3; out.push(f32[0]);
        \\const i8 = new Int8Array([-128]); i8[0]--; out.push(i8[0]);
        \\const oob = new Uint8Array(2); const r = oob[5]++; out.push(String(r), oob[5], oob.length);
        \\const arr = [1, 2]; arr[0] += 10; arr[1]++; arr[3] ??= 7; out.push(JSON.stringify(arr));
        \\const holey = [1, , 3]; holey[1] ??= 9; holey[1]++; out.push(JSON.stringify(holey));
        \\const acc = [0, 0]; let reads = 0; Object.defineProperty(acc, 0, { get() { reads++; return 5; }, set(v) { out.push("set:" + v); } });
        \\acc[0]++; acc[0] += 2; out.push(reads);
        \\const f64 = new Float64Array(3); for (let i = 0; i < 3; i++) for (let k = 0; k < 4; k++) f64[i] += i * 0.5; out.push(f64.join());
        \\print(out.join(" | "));
    ,
        \\0,45 | 0.9000000357627869 | 127 | NaN |  | 2 | [11,3,null,7] | [1,10,3] | set:6 | set:7 | 2 | 0,2,4
        \\
    );
}

test "typed-array species lookups read shape slots and still observe redefinitions" {
    // A fresh engine: the script swaps Uint8Array.prototype.constructor and
    // %TypedArray%[@@species] and restores them.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const u = new Uint8Array([1, 2, 3, 4]);
        \\out.push(u.subarray(1, 3).join(), u.slice(1).join(), u.map((x) => x * 2).join(), u.filter((x) => x & 1).join(), u.subarray(1).constructor === Uint8Array);
        \\class Sub extends Uint8Array {}
        \\const s = new Sub([5, 6, 7]); out.push(s.subarray(1) instanceof Sub, s.slice(0, 1) instanceof Sub);
        \\const own = new Int16Array([1, 2]); own.constructor = { [Symbol.species]: Float64Array }; out.push(own.slice().constructor.name);
        \\const saved = Uint8Array.prototype.constructor; Uint8Array.prototype.constructor = Int32Array; out.push(u.slice(0, 2).constructor.name); Uint8Array.prototype.constructor = saved;
        \\const TA = Object.getPrototypeOf(Uint8Array); const savedSpecies = Object.getOwnPropertyDescriptor(TA, Symbol.species);
        \\let calls = 0; Object.defineProperty(TA, Symbol.species, { get() { calls++; return this; }, configurable: true });
        \\u.subarray(0, 1); u.slice(0, 1); out.push(calls); Object.defineProperty(TA, Symbol.species, savedSpecies);
        \\out.push(u.subarray(2).byteOffset, u.subarray(-1).join());
        \\print(out.join(" | "));
    ,
        \\2,3 | 2,3,4 | 2,4,6,8 | 1,3 | true | true | true | Float64Array | Int32Array | 2 | 2 | 4
        \\
    );
}

test "typed-array and DataView property sites keep canonical numeric keys exotic" {
    // A fresh engine: the script adds properties to Uint8Array.prototype and
    // replaces DataView.prototype.getUint16.
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\Uint8Array.prototype.NaN = "protoNaN"; Uint8Array.prototype.Infinity = "protoInf"; Uint8Array.prototype["-0"] = "neg0"; Uint8Array.prototype["1.5"] = "frac"; Uint8Array.prototype.plain = "ok";
        \\const ta = new Uint8Array(4);
        \\function rd(o) { return [o.NaN, o.Infinity, o["-0"], o["1.5"], o.plain, o.length, typeof o.subarray].join(","); }
        \\for (let i = 0; i < 3; i++) out.push(rd(ta));
        \\ta.own = 7; out.push(ta.own);
        \\const dv = new DataView(new ArrayBuffer(8)); dv.tag = "t";
        \\function dvrw(d, i) { d.setUint16(0, i, true); return d.getUint16(0, true) + d.tag + d.byteLength; }
        \\for (let i = 0; i < 3; i++) out.push(dvrw(dv, i));
        \\const origGet = DataView.prototype.getUint16; DataView.prototype.getUint16 = function () { return -1; };
        \\out.push(dvrw(dv, 9)); DataView.prototype.getUint16 = origGet; out.push(dvrw(dv, 4));
        \\print(out.join(" | "));
    ,
        \\,,,,ok,4,function | ,,,,ok,4,function | ,,,,ok,4,function | 7 | 0t8 | 1t8 | 2t8 | -1t8 | 4t8
        \\
    );
}

test "String.fromCharCode int-argument lists match the general conversion" {
    try helpers.expectPrints(
        \\const out = [];
        \\out.push(String.fromCharCode(72, 105, 33));
        \\out.push(String.fromCharCode(-1, 65601, 0x263a, 66).split("").map(c => c.charCodeAt(0)).join("/"));
        \\out.push(String.fromCharCode(72, 105.9, "33", { valueOf() { return 0x41; } }));
        \\out.push(String.fromCharCode().length);
        \\const many = []; for (let i = 0; i < 70; i++) many.push(97 + (i % 26));
        \\const s64 = String.fromCharCode(...many.slice(0, 64)), s70 = String.fromCharCode(...many);
        \\out.push(s64.length + ":" + s64.slice(60), s70.length + ":" + s70.slice(66));
        \\print(out.join(" | "));
    ,
        \\Hi! | 65535/65/9786/66 | Hi!A | 0 | 64:ijkl | 70:opqr
        \\
    );
}

test "typed-array subarray and slice construct the intrinsic species directly" {
    try helpers.expectPrints(
        \\const out = [];
        \\const a = new Uint16Array([1, 2, 3, 4, 5, 6, 7, 8]);
        \\const s = a.subarray(2, 5); s[0] = 99;
        \\out.push(s.constructor.name + ":" + s.length + ":" + s.byteOffset + ":" + a[2] + ":" + (s.buffer === a.buffer));
        \\const c = a.slice(1, 4); c[0] = 77;
        \\out.push(c.constructor.name + ":" + Array.from(c).join(",") + ":" + a[1] + ":" + (c.buffer !== a.buffer));
        \\out.push(a.subarray(-3).join(",") + "/" + a.slice(-2).join(",") + "/" + a.subarray(6, 2).length + "/" + a.slice(5, 1).length);
        \\class Sub extends Uint16Array {}
        \\const b = new Sub([4, 5, 6]);
        \\out.push(b.subarray(1).constructor.name + "," + b.slice(1).constructor.name);
        \\const d = new Float64Array([1.5, 2.5, 3.5]);
        \\d.constructor = Int8Array; let threw = "";
        \\try { d.slice(0, 2); } catch (e) { threw = e.constructor.name; }
        \\out.push(threw + ":" + d.subarray(0, 2).constructor.name);
        \\const rab = new ArrayBuffer(8, { maxByteLength: 16 });
        \\const t = new Uint8Array(rab); const tr = t.subarray(2);
        \\rab.resize(12); out.push(tr.length + ":" + t.subarray(2, 4).length);
        \\const f = new Uint8Array(rab, 0, 4); rab.resize(2);
        \\let r = ""; try { r = String(f.subarray(1, 3).length); } catch (e) { r = e.constructor.name; } out.push(r);
        \\print(out.join(" | "));
    ,
        \\Uint16Array:3:4:99:true | Uint16Array:77,99,4:2:true | 6,7,8/7,8/0/0 | Sub,Sub | :Int8Array | 10:2 | 0
        \\
    );
}

test "managed native getters on prototype-accessor sites keep receiver checks" {
    try helpers.expectPrints(
        \\const out = [];
        \\const m = new Map([[1, 2], [3, 4]]), st = new Set([1, 2, 3]);
        \\function sz(o) { return o.size; }
        \\let acc = 0; for (let i = 0; i < 50; i++) acc += sz(m) + sz(st);
        \\out.push(acc);
        \\const fake = Object.create(Map.prototype);
        \\function trySz(o) { try { return sz(o); } catch (e) { return e.constructor.name + ":" + e.message; } }
        \\for (let i = 0; i < 3; i++) out.push(trySz(fake));
        \\const getMapSize = Object.getOwnPropertyDescriptor(Map.prototype, "size").get;
        \\const viaSet = Object.create(Set.prototype);
        \\out.push(trySz(viaSet));
        \\try { getMapSize.call(st); } catch (e) { out.push(e.constructor.name + ":" + e.message); }
        \\class M2 extends Map {} const m2 = new M2([[5, 6]]);
        \\for (let i = 0; i < 3; i++) out.push(sz(m2));
        \\const ab = new ArrayBuffer(12); function bl(b) { return b.byteLength; }
        \\let t = 0; for (let i = 0; i < 20; i++) t += bl(ab); out.push(t);
        \\out.push(trySz(Object.create(Set.prototype, { x: { value: 1 } })));
        \\print(out.join(" | "));
    ,
        \\250 | TypeError:Map object expected | TypeError:Map object expected | TypeError:Map object expected | TypeError:Set object expected | TypeError:Map object expected | 1 | 1 | 1 | 240 | TypeError:Set object expected
        \\
    );
}

test "Set size getter called directly keeps its receiver errors and native frame" {
    try helpers.expectPrints(
        \\const g = Object.getOwnPropertyDescriptor(Set.prototype, "size").get;
        \\for (const v of [1, undefined, {}, new Map(), new WeakSet()]) { try { g.call(v); } catch (e) { print(e.constructor.name + ":" + e.message); } }
        \\print(g.call(new Set([1, 2])), g.name, g.length);
        \\try { Reflect.get(Set.prototype, "size"); } catch (e) { print(e.stack.split("\n").slice(0, 2).join(" / ")); }
    ,
        \\TypeError:Set object expected
        \\TypeError:Set object expected
        \\TypeError:Set object expected
        \\TypeError:Set object expected
        \\TypeError:Set object expected
        \\2 get size 0
        \\    at get size (native) /     at get (native)
        \\
    );
}

test "__proto__ getter called in place keeps proxy traps and nullish errors" {
    try helpers.expectPrints(
        \\const out = [];
        \\class A {} class B extends A {}
        \\const b = new B(), o = {}, nul = Object.create(null);
        \\function pr(x) { return x.__proto__; }
        \\for (let i = 0; i < 3; i++) out.push([pr(b) === B.prototype, pr(o) === Object.prototype, pr(nul), pr(1) === Number.prototype, pr("s") === String.prototype].join(","));
        \\const g = Object.getOwnPropertyDescriptor(Object.prototype, "__proto__").get;
        \\for (const v of [undefined, null]) { try { g.call(v); } catch (e) { out.push(e.constructor.name + ":" + e.message); } }
        \\const p = new Proxy({}, { getPrototypeOf() { out.push("trap"); return Array.prototype; } });
        \\out.push(pr(p) === Array.prototype);
        \\const q = new Proxy({}, { getPrototypeOf() { throw new RangeError("boom"); } });
        \\try { pr(q); } catch (e) { out.push(e.constructor.name + ":" + e.message); }
        \\out.push(g.name + "/" + g.length);
        \\print(out.join(" | "));
    ,
        \\true,true,,true,true | true,true,,true,true | true,true,,true,true | TypeError:cannot convert undefined or null to object | TypeError:cannot convert undefined or null to object | trap | true | RangeError:boom | get __proto__/0
        \\
    );
}

test "managed getters two prototype links up throw from the field site" {
    try helpers.expectPrints(
        \\const deep = Object.create(Object.create(Map.prototype));
        \\function sz(o) { try { return o.size; } catch (e) { return e.constructor.name + ":" + e.message; } }
        \\const out = []; for (let i = 0; i < 3; i++) out.push(sz(deep));
        \\const real = Object.create(Object.create(new Set([1, 2])));
        \\out.push(sz(real));
        \\print(out.join(" | "));
    ,
        \\TypeError:Map object expected | TypeError:Map object expected | TypeError:Map object expected | TypeError:Set object expected
        \\
    );
}

test "field reads on Proxy receivers and Proxy prototypes reach the get trap" {
    try helpers.expectPrints(
        \\const out = [];
        \\const t = { a: 1, b: 2 };
        \\const p = new Proxy(t, { get(target, key, recv) { return key === "b" ? (recv === p ? "R" : "?") : Reflect.get(target, key, recv); } });
        \\function rd(o) { return o.a + "," + o.b + "," + o.zz; }
        \\for (let i = 0; i < 3; i++) out.push(rd(p));
        \\const plain = new Proxy(t, {});
        \\for (let i = 0; i < 3; i++) out.push(rd(plain));
        \\const { proxy: rp, revoke } = Proxy.revocable(t, {}); out.push(rd(rp)); revoke();
        \\try { rd(rp); } catch (e) { out.push(e.constructor.name); }
        \\const child = Object.create(new Proxy({ zz: 9 }, { get(tg, k, r) { return k === "zz" ? (r === child ? "child" : "no") : undefined; } }));
        \\for (let i = 0; i < 3; i++) out.push(rd(child));
        \\print(out.join(" | "));
    ,
        \\1,R,undefined | 1,R,undefined | 1,R,undefined | 1,2,undefined | 1,2,undefined | 1,2,undefined | 1,2,undefined | TypeError | undefined,undefined,child | undefined,undefined,child | undefined,undefined,child
        \\
    );
}

test "Reflect.set with a distinct receiver updates its own writable data in place" {
    try helpers.expectPrints(
        \\const out = [];
        \\const t = { a: 1 };
        \\const p = new Proxy(t, { set(tg, k, v, r) { return Reflect.set(tg, k, v, r); } });
        \\for (let i = 0; i < 3; i++) { p.a = i; p.n = i * 10; }
        \\out.push(JSON.stringify(t));
        \\Object.defineProperty(t, "ro", { value: 5, writable: false, enumerable: true, configurable: true });
        \\out.push(Reflect.set(t, "ro", 6, p) + ":" + t.ro);
        \\Object.defineProperty(t, "acc", { get() { return 1; }, set(v) { out.push("setter " + v); }, configurable: true });
        \\out.push(Reflect.set({}, "acc", 7, p) + ":" + Object.getOwnPropertyDescriptor(t, "acc").set.name);
        \\const other = { a: 0 }, src = { a: 9 };
        \\out.push(Reflect.set(src, "a", 3, other) + ":" + other.a + ":" + src.a);
        \\const frozen = Object.freeze({ a: 1 });
        \\out.push(Reflect.set({ a: 0 }, "a", 2, frozen) + ":" + frozen.a);
        \\const ne = Object.preventExtensions({ a: 1 });
        \\out.push(Reflect.set({}, "a", 4, ne) + ":" + ne.a + ":" + Reflect.set({}, "b", 4, ne) + ":" + ne.b);
        \\const arr = [1, 2]; out.push(Reflect.set({}, "length", 1, arr) + ":" + arr.length);
        \\const traced = new Proxy({ a: 1 }, { defineProperty(tg, k, d) { out.push("def " + k + " " + JSON.stringify(d)); return Reflect.defineProperty(tg, k, d); } });
        \\out.push(Reflect.set({}, "a", 8, traced));
        \\print(out.join(" | "));
    ,
        \\{"a":2,"n":20} | false:5 | false:set | true:3:9 | false:1 | true:4:false:undefined | true:1 | def a {"value":8} | true
        \\
    );
}

test "Reflect.set reads ordinary data slots along the prototype chain" {
    try helpers.expectPrints(
        \\const proto = { w: 1 }; Object.defineProperty(proto, "r", { value: 2, writable: false });
        \\const o = Object.create(proto);
        \\const out = [Reflect.set(o, "w", 5), Object.hasOwn(o, "w"), o.w, proto.w, Reflect.set(o, "r", 6), Object.hasOwn(o, "r"), o.r];
        \\const recv = {}; out.push(Reflect.set(o, "w", 7, recv), recv.w, Object.hasOwn(o, "w") ? o.w : "-");
        \\class A { set x(v) { this._x = v; } } class B extends A { m() { super.x = 4; return this._x; } }
        \\out.push(new B().m());
        \\print(out.join(","));
    ,
        \\true,true,5,1,false,false,2,true,7,5,4
        \\
    );
}

test "Object.freeze and Object.seal on ordinary objects rewrite shape flags" {
    try helpers.expectPrints(
        \\"use strict";
        \\const out = [];
        \\const sym = Symbol("s");
        \\function mk(i) { return { a: i, 2: "two", [sym]: 1, get g() { return this.a; }, set g(v) { out.push("set " + v); } }; }
        \\for (let i = 0; i < 3; i++) {
        \\  const f = Object.freeze(mk(i)), s = Object.seal(mk(i)), plain = mk(i);
        \\  const d = Object.getOwnPropertyDescriptor(f, "a"), ds = Object.getOwnPropertyDescriptor(s, "a"), dg = Object.getOwnPropertyDescriptor(f, "g");
        \\  out.push([Object.isFrozen(f), Object.isSealed(f), Object.isExtensible(f), d.writable, d.configurable, Object.isFrozen(s), Object.isSealed(s), ds.writable, ds.configurable, typeof dg.set, dg.configurable, Object.getOwnPropertyDescriptor(f, sym).writable, Object.getOwnPropertyDescriptor(f, "2").writable].join(""));
        \\  try { f.a = 9; } catch (e) { out.push(e.constructor.name); }
        \\  try { f.z = 9; } catch (e) { out.push(e.constructor.name); }
        \\  s.a = 7; out.push(s.a); f.g = 5;
        \\  try { delete s.a; } catch (e) { out.push(e.constructor.name); }
        \\  plain.a = 8; plain.z = 1; delete plain.a; out.push(JSON.stringify(plain) + Object.isFrozen(plain));
        \\}
        \\const empty = Object.freeze({}); out.push(Object.isFrozen(empty));
        \\out.push(Object.isFrozen(Object.freeze(Object.create(null, { x: { value: 1, writable: true, configurable: true } }))));
        \\const arr = Object.freeze([1, 2]); out.push(Object.isFrozen(arr));
        \\print(out.join(" "));
    ,
        \\truetruefalsefalsefalsefalsetruetruefalsefunctionfalsefalsefalse TypeError TypeError 7 set 5 TypeError {"2":"two","z":1}false truetruefalsefalsefalsefalsetruetruefalsefunctionfalsefalsefalse TypeError TypeError 7 set 5 TypeError {"2":"two","z":1}false truetruefalsefalsefalsefalsetruetruefalsefunctionfalsefalsefalse TypeError TypeError 7 set 5 TypeError {"2":"two","z":1}false true true true
        \\
    );
}

test "Object.freeze leaves private fields and brands of class instances alone" {
    try helpers.expectPrints(
        \\class P { #x = 1; #m() { return this.#x; } bump() { this.#x++; return this.#m(); } }
        \\const out = [];
        \\for (let i = 0; i < 3; i++) { const p = Object.freeze(new P()); out.push(p.bump(), p.bump(), Object.isFrozen(p)); }
        \\const q = Object.seal(new P()); out.push(q.bump(), Object.isSealed(q));
        \\print(out.join(","));
    ,
        \\2,3,true,2,3,true,2,3,true,2,true
        \\
    );
}

test "Array.from steps pristine collection and array iterators directly" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const st = new Set([1, 2, 3]), m = new Map([["a", 1], ["b", 2]]);
        \\out.push(Array.from(st).join(), Array.from(m).join("|"), Array.from(m.keys()).join(), Array.from(m.values()).join());
        \\out.push(Array.from(st, (x, i) => { if (x === 1) st.add(9); return x * 10 + i; }).join());
        \\const arr = [1, , 3]; out.push(JSON.stringify(Array.from(arr.values())));
        \\const grow = [1, 2]; out.push(Array.from(grow.values(), x => { if (grow.length < 4) grow.push(x + 10); return x; }).join());
        \\const it = new Set([7, 8]).values();
        \\out.push(Array.from({ [Symbol.iterator]() { return it; } }).join(), JSON.stringify(it.next()));
        \\const SetProtoNext = Object.getPrototypeOf(new Set().values()).next;
        \\Object.getPrototypeOf(new Set().values()).next = function () { const r = SetProtoNext.call(this); if (!r.done) r.value = "p" + r.value; return r; };
        \\out.push(Array.from(new Set([1, 2])).join());
        \\Object.getPrototypeOf(new Set().values()).next = SetProtoNext;
        \\class MyArr extends Array {} out.push(MyArr.from(new Set([4, 5])).constructor.name);
        \\print(out.join(" ; "));
    ,
        \\1,2,3 ; a,1|b,2 ; a,b ; 1,2 ; 10,21,32,93 ; [1,null,3] ; 1,2,11,12 ; 7,8 ; {"done":true} ; p1,p2 ; MyArr
        \\
    );
}

test "Array.from over generators, user iterators and strings" {
    try helpers.expectPrints(
        \\function* g() { yield 1; yield 2; }
        \\const user = { [Symbol.iterator]() { let i = 0; return { next() { return { done: i > 2, value: i++ }; } }; } };
        \\print(Array.from(g()).join(), Array.from(user).join(), Array.from("hey").join());
    ,
        \\1,2 0,1,2 h,e,y
        \\
    );
}

test "mutating a fresh literal leaves its hashed shape intact for later literals" {
    try helpers.expectPrints(
        \\const out = [];
        \\const proto = { p: 1 };
        \\for (let i = 0; i < 4; i++) {
        \\  const a = { x: i, y: 2 }; delete a.x;
        \\  const b = { x: i, y: 2 }; Object.freeze(b);
        \\  const c = { x: i, y: 2 }; Object.setPrototypeOf(c, proto);
        \\  const d = { x: i, y: 2 }; Object.defineProperty(d, "y", { enumerable: false });
        \\  const e = { x: i, y: 2 };
        \\  out.push([Object.keys(a), Object.isFrozen(b), c.p, Object.keys(d), Object.keys(e), Object.isFrozen(e), e.p, Object.getPrototypeOf(e) === Object.prototype].join("/"));
        \\  e.z = 3; delete e.y; out.push(JSON.stringify(e));
        \\}
        \\print(out.join(" "));
    ,
        \\y/true/1/x/x,y/false//true {"x":0,"z":3} y/true/1/x/x,y/false//true {"x":1,"z":3} y/true/1/x/x,y/false//true {"x":2,"z":3} y/true/1/x/x,y/false//true {"x":3,"z":3}
        \\
    );
}

test "literal parameter defaults compile without a parameter scope" {
    try helpers.expectPrints(
        \\const out = [];
        \\function g(a, b = 2, c = "x", d = -1.5, e = null, f = true, h = 10n) { return [a, b, c, d, e, f, typeof h, arguments.length, g.length].join(); }
        \\out.push(g(1), g(1, undefined, "y", 0, 0, false, 1n));
        \\function m(a, b = 1) { a = 5; return arguments[0]; }
        \\out.push(m(9));
        \\function v(a, b = 1) { var a; var b = b + 1; return [a, b].join(); }
        \\out.push(v(3), v(3, 7));
        \\function cl(a = 1) { return () => a; }
        \\out.push(cl()(), cl(4)());
        \\function fd(a = 1) { function a() {} return typeof a; }
        \\out.push(fd());
        \\const arrow = (x, y = 3) => x + y; out.push(arrow(1), arrow(1, 1));
        \\function tdz(a = b, b = 1) { return a; } try { tdz(); } catch (e) { out.push(e.constructor.name); }
        \\function ref(a = 1, b = a + 1) { return b; } out.push(ref());
        \\try { eval("function bad(a = 1) { 'use strict'; }"); } catch (e) { out.push(e.constructor.name); }
        \\try { eval("function dup(a, a = 1) {}"); } catch (e) { out.push(e.constructor.name); }
        \\print(out.join(" | "));
    ,
        \\1,2,x,-1.5,,true,bigint,1,1 | 1,2,y,0,0,false,bigint,7,1 | 9 | 3,2 | 3,8 | 1 | 4 | function | 4 | 2 | ReferenceError | 2 | SyntaxError | SyntaxError
        \\
    );
}

test "for-of over strings steps Latin-1 units in the resident arm" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const t = "abé中😀z";
        \\for (let k = 0; k < 2; k++) { const parts = []; for (const c of t) parts.push(c.length + ":" + c.codePointAt(0)); out.push(parts.join(",")); }
        \\const it = "xy"[Symbol.iterator](); for (const c of it) { out.push(c); break; } out.push(JSON.stringify(it.next()), JSON.stringify(it.next()));
        \\const SIP = Object.getPrototypeOf(""[Symbol.iterator]()); const orig = SIP.next;
        \\SIP.next = function () { const r = orig.call(this); if (!r.done) r.value = r.value.toUpperCase(); return r; };
        \\let up = ""; for (const c of "abc") up += c; out.push(up); SIP.next = orig;
        \\let lone = []; for (const c of "\ud800q") lone.push(c.charCodeAt(0)); out.push(lone.join());
        \\out.push([..."hey"].join("-"), Array.from("hi").join("+"));
        \\print(out.join(" | "));
    ,
        \\1:97,1:98,1:233,1:20013,2:128512,1:122 | 1:97,1:98,1:233,1:20013,2:128512,1:122 | x | {"value":"y","done":false} | {"done":true} | ABC | 55296,113 | h-e-y | h+i
        \\
    );
}

test "string plus int32 on flat Latin-1 strings formats the digits once" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (const i of [0, 7, -12, 2147483647, -2147483648, 1e9 | 0]) out.push("a" + i + "b", i + "z", "" + i, "中" + i === "中" + String(i));
        \\let s = "x"; for (let i = 0; i < 5; i++) s = s + i; out.push(s);
        \\let r = "p"; for (let i = 0; i < 3; i++) r = i + r; out.push(r);
        \\print(out.join(","));
    ,
        \\a0b,0z,0,true,a7b,7z,7,true,a-12b,-12z,-12,true,a2147483647b,2147483647z,2147483647,true,a-2147483648b,-2147483648z,-2147483648,true,a1000000000b,1000000000z,1000000000,true,x01234,210p
        \\
    );
}

test "ToPropertyDescriptor reads plain descriptor objects off their slots" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const show = (o, k) => JSON.stringify(Object.getOwnPropertyDescriptor(o, k), (key, v) => typeof v === "function" ? "fn" : v);
        \\for (let i = 0; i < 2; i++) {
        \\  const o = {};
        \\  Object.defineProperty(o, "a", { value: i, writable: true });
        \\  Object.defineProperty(o, "b", { get() { return 1; }, enumerable: 1 });
        \\  Object.defineProperty(o, "c", {});
        \\  Object.defineProperty(o, "a", { configurable: 0 });
        \\  out.push(show(o, "a"), show(o, "b"), show(o, "c"));
        \\}
        \\for (const bad of [{ get: 1 }, { set: "x" }, { value: 1, get() {} }, { writable: true, set: undefined }]) {
        \\  try { Object.defineProperty({}, "k", bad); out.push("ok"); } catch (e) { out.push(e.constructor.name + ":" + e.message); }
        \\}
        \\const inherited = Object.create({ value: 42, enumerable: true });
        \\const o2 = {}; Object.defineProperty(o2, "v", inherited); out.push(show(o2, "v"));
        \\const withGetter = { get value() { out.push("read value"); return 7; } };
        \\const o3 = {}; Object.defineProperty(o3, "w", withGetter); out.push(show(o3, "w"));
        \\Object.prototype.enumerable = true;
        \\const o4 = {}; Object.defineProperty(o4, "e", { value: 1 }); out.push(show(o4, "e"));
        \\delete Object.prototype.enumerable;
        \\const nullProto = Object.create(null); nullProto.value = 3;
        \\const o5 = {}; Object.defineProperty(o5, "n", nullProto); out.push(show(o5, "n"));
        \\print(out.join(" | "));
    ,
        \\{"value":0,"writable":true,"enumerable":false,"configurable":false} | {"get":"fn","enumerable":true,"configurable":false} | {"writable":false,"enumerable":false,"configurable":false} | {"value":1,"writable":true,"enumerable":false,"configurable":false} | {"get":"fn","enumerable":true,"configurable":false} | {"writable":false,"enumerable":false,"configurable":false} | TypeError:getter or setter is not a function | TypeError:getter or setter is not a function | TypeError:cannot have a getter or setter and a value or writable | TypeError:cannot have a getter or setter and a value or writable | {"value":42,"writable":false,"enumerable":true,"configurable":false} | read value | {"value":7,"writable":false,"enumerable":false,"configurable":false} | {"value":1,"writable":false,"enumerable":true,"configurable":false} | {"value":3,"writable":false,"enumerable":false,"configurable":false}
        \\
    );
}

test "Proxy get invariants on Array targets: dense elements and writable length are free" {
    try helpers.expectPrints(
        \\const out = [];
        \\const lie = { get(t, k) { return k === "length" ? 99 : "lie"; } };
        \\const try_ = f => { try { return String(f()); } catch (e) { return e.constructor.name; } };
        \\const a = [1, 2, 3], pa = new Proxy(a, lie);
        \\for (let i = 0; i < 2; i++) out.push(try_(() => pa[0]), try_(() => pa.length), try_(() => pa[10]));
        \\const fr = Object.freeze([1, 2]), pf = new Proxy(fr, lie);
        \\out.push(try_(() => pf[0]), try_(() => pf.length));
        \\const ro = [1, 2]; Object.defineProperty(ro, "length", { writable: false }); const pr = new Proxy(ro, lie);
        \\out.push(try_(() => pr.length), try_(() => pr[1]));
        \\const nc = [1, 2]; Object.defineProperty(nc, 0, { value: 1, writable: false, configurable: false }); const pn = new Proxy(nc, lie);
        \\out.push(try_(() => pn[0]), try_(() => pn[1]));
        \\const named = [1]; Object.defineProperty(named, "x", { value: 5, writable: false, configurable: false }); const px = new Proxy(named, lie);
        \\out.push(try_(() => px.x));
        \\const ok = new Proxy([5, 6], { get(t, k, r) { return Reflect.get(t, k, r); } });
        \\let s = 0; for (let k = 0; k < 3; k++) for (let j = 0; j < ok.length; j++) s += ok[j]; out.push(s, ok.map(x => x * 2).join());
        \\print(out.join(","));
    ,
        \\lie,99,lie,lie,99,lie,TypeError,TypeError,TypeError,lie,TypeError,lie,TypeError,33,10,12
        \\
    );
}

test "Reflect.get answers own data elements and slots before the receiver walk" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const recv = { tag: "R" };
        \\const o = { a: 1, get g() { return this.tag; } }, child = Object.create(o);
        \\const arr = [10, , 30], ta = new Int8Array([7, -1]);
        \\for (let i = 0; i < 2; i++) {
        \\  out.push(Reflect.get(o, "a", recv), Reflect.get(o, "g", recv), Reflect.get(child, "a", recv), Reflect.get(child, "g"), Reflect.get(o, "zz", recv));
        \\  out.push(Reflect.get(arr, "0", recv), Reflect.get(arr, 1, recv), Reflect.get(arr, "2"), Reflect.get(arr, 5), Reflect.get(arr, "length", recv));
        \\  out.push(Reflect.get(ta, "1", recv), Reflect.get(ta, 9), Reflect.get("abc".split(""), "-1"));
        \\}
        \\Array.prototype[1] = "proto"; out.push(Reflect.get(arr, 1)); delete Array.prototype[1];
        \\const accArr = [1]; Object.defineProperty(accArr, 0, { get() { return this === recv ? "recv" : "self"; } });
        \\out.push(Reflect.get(accArr, 0, recv), Reflect.get(accArr, 0));
        \\print(out.join(","));
    ,
        \\1,R,1,,,10,,30,,3,-1,,,1,R,1,,,10,,30,,3,-1,,,proto,recv,self
        \\
    );
}

test "small index keys reach Proxy traps and key lists as cached decimal strings" {
    try helpers.expectPrints(
        \\const seen = [];
        \\const p = new Proxy([5, 6, 7], { get(t, k, r) { if (typeof k === "string") seen.push(typeof k + k); return Reflect.get(t, k, r); } });
        \\let s = 0; for (let i = 0; i < p.length; i++) s += p[i];
        \\const big = []; big[300] = 1; big[255] = 2;
        \\print(s, seen.join(","), Object.keys(big).join(), Object.keys([1, 2]).map(k => k + k).join());
    ,
        \\18 stringlength,string0,stringlength,string1,stringlength,string2,stringlength 255,300 00,11
        \\
    );
}

test "index reads on a Proxy take the inline get trap with string keys" {
    try helpers.expectPrints(
        \\const out = [];
        \\const keys = [];
        \\const p = new Proxy([1, 2, 3], { get(t, k) { keys.push(typeof k + ":" + String(k)); return t[k]; } });
        \\for (let r = 0; r < 2; r++) for (const i of [0, 2, 1000, 2147483647]) out.push(p[i]);
        \\out.push(keys.join(" "));
        \\const thrower = new Proxy([], { get() { throw new RangeError("t"); } });
        \\for (let r = 0; r < 2; r++) { try { thrower[0]; } catch (e) { out.push(e.constructor.name); } }
        \\const { proxy: rp, revoke } = Proxy.revocable([9], {}); out.push(rp[0]); revoke();
        \\try { rp[0]; } catch (e) { out.push(e.constructor.name); }
        \\const fwd = new Proxy([4, 5], {}); let s = 0; for (let r = 0; r < 3; r++) for (let i = 0; i < 2; i++) s += fwd[i]; out.push(s);
        \\const bad = new Proxy([1], { get: 5 }); try { bad[0]; } catch (e) { out.push(e.constructor.name); }
        \\const tp = new Proxy(new Uint8Array([7, 8]), { get(t, k) { return typeof k + t[k]; } }); out.push(tp[1], tp[-1]);
        \\print(out.join(","));
    ,
        \\1,3,,,1,3,,,string:0 string:2 string:1000 string:2147483647 string:0 string:2 string:1000 string:2147483647,RangeError,RangeError,9,TypeError,27,TypeError,string8,stringundefined
        \\
    );
}

test "resident gosub/ret keep finally control flow" {
    try helpers.expectPrints(
        \\const out = [];
        \\function r1() { try { return "try"; } finally { out.push("f1"); } }
        \\function r2() { try { return "try"; } finally { return "fin"; } }
        \\function r3() { let s = ""; for (let i = 0; i < 4; i++) { try { if (i === 1) continue; if (i === 3) break; s += i; } finally { s += "f"; } } return s; }
        \\function r4() { let s = ""; try { try { s += "a"; throw new Error("x"); } finally { s += "b"; } } catch (e) { s += "c" + e.message; } finally { s += "d"; } return s; }
        \\function r5() { try { throw 1; } finally { throw 2; } }
        \\function* g() { try { yield 1; yield 2; } finally { out.push("gfin"); } }
        \\function r6() { let n = 0; for (let k = 0; k < 1000; k++) { try { n += k; } finally { n -= 1; } } return n; }
        \\out.push(r1(), r2(), r3(), r4());
        \\try { r5(); } catch (e) { out.push("r5:" + e); }
        \\for (const v of g()) { out.push(v); if (v === 1) break; }
        \\out.push(r6());
        \\print(out.join(","));
    ,
        \\f1,try,fin,0ff2ff,abcxd,r5:2,1,gfin,498500
        \\
    );
}

test "for-of over an iterator object skips the intrinsic return-this @@iterator call" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const a = [5, 6];
        \\for (let r = 0; r < 2; r++) { let s = ""; for (const k of a.keys()) s += k; for (const [i, v] of a.entries()) s += i + ":" + v; out.push(s); }
        \\const m = new Map([["x", 1]]); for (const [k, v] of m.entries()) out.push(k + v);
        \\function* g() { yield "g1"; yield "g2"; } for (const v of g()) out.push(v);
        \\const IterProto = Object.getPrototypeOf(Object.getPrototypeOf([].keys()));
        \\const orig = IterProto[Symbol.iterator];
        \\IterProto[Symbol.iterator] = function () { out.push("custom"); return orig.call(this); };
        \\for (const k of [9].keys()) out.push(k);
        \\IterProto[Symbol.iterator] = orig;
        \\Number.prototype[Symbol.iterator] = orig;
        \\try { for (const x of 5) out.push(x); } catch (e) { out.push(e.constructor.name); }
        \\delete Number.prototype[Symbol.iterator];
        \\const self = { next() { return { done: true }; }, [Symbol.iterator]: orig }; for (const x of self) out.push(x); out.push("self-ok");
        \\print(out.join(","));
    ,
        \\010:51:6,010:51:6,x1,g1,g2,custom,0,TypeError,self-ok
        \\
    );
}

test "captured Error stacks format frames without per-frame allocations" {
    try helpers.expectPrints(
        \\function inner() { return new Error("boom"); }
        \\function outer() { const made = inner(); return made; }
        \\const e = outer();
        \\const lines = e.stack.split("\n");
        \\print(lines.length, lines[0].replace(/\(.*:(\d+):(\d+)\)/, "(F:$1:$2)"), lines[1].replace(/\(.*:(\d+):(\d+)\)/, "(F:$1:$2)"));
        \\const n = [1].map(function mapper() { return new Error("n"); })[0];
        \\print(n.stack.split("\n").slice(0, 2).map(l => l.replace(/\(.*:(\d+):(\d+)\)/, "(F:$1:$2)")).join(" | "));
    ,
        \\4     at inner (F:1:36)     at outer (F:2:38)
        \\    at mapper (F:6:55) |     at map (native)
        \\
    );
}

test "default sort compares string elements by code units in place" {
    try helpers.expectPrints(
        \\const out = [];
        \\out.push(["pear", "apple", "fig", "kiwi", "banana", "apple"].sort().join());
        \\out.push(["b", 10, "a", 9, undefined, "10", null, 1].sort().join("|"));
        \\out.push(["\u{1F600}", "￿", "z", "é", ""].sort().map(s => s.codePointAt(0).toString(16)).join());
        \\const ropes = []; for (let i = 0; i < 5; i++) { let t = "k"; for (let j = 0; j < 20; j++) t += String.fromCharCode(97 + ((i * 7 + j) % 26)); ropes.push(t); }
        \\out.push(ropes.slice().sort().map(s => s.slice(0, 4)).join());
        \\const objs = [{ toString() { return "b"; } }, "a", { toString() { return "c"; } }]; out.push(objs.sort().map(String).join());
        \\const stable = [["b", 1], ["a", 2], ["b", 3], ["a", 4]].map(p => Object.assign(new String(p[0]), { n: p[1] })); out.push(stable.sort().map(s => s + s.n).join());
        \\print(out.join(" ; "));
    ,
        \\apple,apple,banana,fig,kiwi,pear ; 1|10|10|9|a|b|| ; 7a,e9,1f600,e000,ffff ; kabc,kcde,khij,kopq,kvwx ; a,b,c ; a2,a4,b1,b3
        \\
    );
}

test "Array.of with the intrinsic Array builds the dense array directly" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (let i = 0; i < 2; i++) out.push(JSON.stringify(Array.of(1, "a", null, undefined)), Array.of().length, Array.of(7).length);
        \\class A extends Array {} const a = A.of(1, 2); out.push(a.constructor.name, a.length);
        \\function C(n) { this.made = n; } const c = Array.of.call(C, 4, 5); out.push(c.made, c[1], c.length);
        \\const o = Array.of.call(undefined, 8); out.push(Array.isArray(o), o[0]);
        \\const saved = Array.prototype; out.push(Object.getPrototypeOf(Array.of(1)) === saved);
        \\print(out.join(","));
    ,
        \\[1,"a",null,null],0,1,[1,"a",null,null],0,1,A,2,2,5,2,true,8,true
        \\
    );
}

test "resident in operator answers own hits and defers misses" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const a = [1, , 3]; const o = { x: 1, [Symbol.for("s")]: 2 }; delete o.y; const o2 = { y: 1 }; delete o2.y;
        \\const sym = Symbol.for("s"), child = Object.create(o), ta = new Uint8Array(2);
        \\for (let r = 0; r < 2; r++) out.push(0 in a, 1 in a, 2 in a, 3 in a, -1 in a, "0" in a, "length" in a, "x" in o, "y" in o2, sym in o, "x" in child, "toString" in o, 1 in ta, 5 in ta, "push" in a);
        \\Array.prototype[1] = "p"; out.push(1 in a); delete Array.prototype[1];
        \\try { "x" in 5; } catch (e) { out.push(e.constructor.name); }
        \\const p = new Proxy({}, { has(t, k) { out.push("has:" + String(k)); return true; } }); out.push(0 in p, "q" in p);
        \\print(out.join(","));
    ,
        \\true,false,true,false,false,true,true,true,false,true,true,true,true,false,true,true,false,true,false,false,true,true,true,false,true,true,true,true,false,true,true,TypeError,has:0,has:q,true,true
        \\
    );
}

test "resident is_undefined_or_null drives optional chains and nullish operators" {
    try helpers.expectPrints(
        \\const out = [];
        \\const vals = [undefined, null, 0, "", false, NaN, {}, { f() { return "called"; } }, document_all_like()];
        \\function document_all_like() { return { f: null }; }
        \\for (let r = 0; r < 2; r++) for (const v of vals) out.push(String(v?.f?.()), String(v ?? "dflt"), v == null);
        \\let n = null; n ??= 4; let z = 0; z ??= 9; out.push(n, z);
        \\print(out.join(","));
    ,
        \\undefined,dflt,true,undefined,dflt,true,undefined,0,false,undefined,,false,undefined,false,false,undefined,NaN,false,undefined,[object Object],false,called,[object Object],false,undefined,[object Object],false,undefined,dflt,true,undefined,dflt,true,undefined,0,false,undefined,,false,undefined,false,false,undefined,NaN,false,undefined,[object Object],false,called,[object Object],false,undefined,[object Object],false,4,0
        \\
    );
}

test "resident typeof, unary plus and bitwise not on primitives" {
    try helpers.expectPrints(
        \\const out = [];
        \\const vals = [1, -0, 1.5, NaN, "s", "", true, undefined, null, 10n, Symbol("q"), {}, [], function () {}, class {}, new Proxy(function () {}, {}), new Proxy({}, {})];
        \\for (let r = 0; r < 2; r++) out.push(vals.map(v => typeof v).join("/"));
        \\for (const v of [3, -2.5, "7", "x", true, null, undefined, { valueOf() { return 4; } }]) out.push(+v);
        \\try { +10n; } catch (e) { out.push(e.constructor.name); }
        \\for (const v of [0, 5, -1, 2147483647, -2147483648, 1.9, "3", 2 ** 32 + 1]) out.push(~v);
        \\out.push(String(~5n), ~~3.7, typeof typeof 1);
        \\print(out.join(","));
    ,
        \\number/number/number/number/string/string/boolean/undefined/object/bigint/symbol/object/object/function/function/function/object,number/number/number/number/string/string/boolean/undefined/object/bigint/symbol/object/object/function/function/function/object,3,-2.5,7,NaN,1,0,NaN,4,TypeError,-1,-6,0,-2147483648,2147483647,-2,-4,-2,-6,3,string
        \\
    );
}

test "resident push_empty_string yields the shared empty string" {
    try helpers.expectPrints(
        \\let parts = [];
        \\for (let i = 0; i < 3; i++) { let s = ""; s += i; parts.push(s, "".length, "" === String(), typeof "", [""].join("|")); }
        \\print(parts.join(","));
    ,
        \\0,0,true,string,,1,0,true,string,,2,0,true,string,
        \\
    );
}

test "resident 32-bit if_true branches over long operands" {
    try helpers.expectPrints(
        \\const o = {}; for (let i = 0; i < 40; i++) o["k" + i] = i;
        \\const out = [];
        \\function or_(a) { return a || (o.k0 + o.k1 + o.k2 + o.k3 + o.k4 + o.k5 + o.k6 + o.k7 + o.k8 + o.k9 + o.k10 + o.k11 + o.k12 + o.k13 + o.k14 + o.k15 + o.k16 + o.k17 + o.k18 + o.k19 + o.k20 + o.k21 + o.k22 + o.k23 + o.k24 + o.k25 + o.k26 + o.k27 + o.k28 + o.k29 + o.k30 + o.k31 + o.k32 + o.k33 + o.k34 + o.k35 + o.k36 + o.k37 + o.k38 + o.k39); }
        \\function dw(n) { let c = 0; do { c += o.k0 + o.k1 + o.k2 + o.k3 + o.k4 + o.k5 + o.k6 + o.k7 + o.k8 + o.k9 + o.k10 + o.k11 + o.k12 + o.k13 + o.k14 + o.k15 + o.k16 + o.k17 + o.k18 + o.k19 + o.k20 + o.k21 + o.k22 + o.k23 + o.k24 + o.k25 + o.k26 + o.k27 + o.k28 + o.k29 + o.k30 + o.k31 + o.k32 + o.k33 + o.k34 + o.k35 + o.k36 + o.k37 + o.k38 + o.k39; n--; } while (n > 0); return c; }
        \\for (let r = 0; r < 3; r++) out.push(or_(0), or_(7), or_("s"), or_({}) !== 0, or_(null), dw(1), dw(3));
        \\print(out.join(","));
    ,
        \\780,7,s,true,780,780,2340,780,7,s,true,780,780,2340,780,7,s,true,780,780,2340
        \\
    );
}

test "resident check_brand passes own brands and defers failures" {
    try helpers.expectPrints(
        \\const out = [];
        \\class P { #v = 1; #m() { return this.#v; } get #g() { return this.#v * 10; } static #s() { return "S"; } run() { return this.#m() + this.#g; } static st() { return P.#s(); } static probe(o) { try { return o.#m(); } catch (e) { return e.constructor.name; } } }
        \\const p = new P();
        \\for (let i = 0; i < 3; i++) out.push(p.run(), P.st(), P.probe({}), P.probe(p));
        \\try { P.prototype.run.call({}); } catch (e) { out.push(e.constructor.name + ":" + e.message); }
        \\class Q extends P { #q() { return "q"; } both() { return this.run() + this.#q(); } }
        \\out.push(new Q().both());
        \\print(out.join(","));
    ,
        \\11,S,TypeError,1,11,S,TypeError,1,11,S,TypeError,1,TypeError:invalid brand on object,11q
        \\
    );
}

test "resident perm4 keeps postfix element updates" {
    try helpers.expectPrints(
        \\const out = [];
        \\const a = [1, 2, 3], o = { n: 5 }, cnt = {};
        \\for (let i = 0; i < 3; i++) { out.push(a[i]++, a[i], a[i % 2]--, o["n"]++); cnt["k" + (i & 1)] = (cnt["k" + (i & 1)] | 0); cnt["k" + (i & 1)]++; }
        \\const s = "x"; let ok = true; try { const t = [s]; out.push(t[0]++); } catch (e) { ok = false; } out.push(ok, a.join(), o.n, JSON.stringify(cnt));
        \\print(out.join(","));
    ,
        \\1,2,2,5,2,3,3,6,3,4,1,7,NaN,true,0,2,4,8,{"k0":2,"k1":1}
        \\
    );
}

test "resident for_in_next hands out own snapshot keys and defers the rest" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (let r = 0; r < 2; r++) {
        \\  const o = { a: 1, b: 2, c: 3, 7: "n", [Symbol("s")]: 4 };
        \\  Object.defineProperty(o, "hidden", { value: 1, enumerable: false });
        \\  const seen = [];
        \\  for (const k in o) { seen.push(k); if (k === "a") { delete o.b; o.z = 9; } }
        \\  out.push(seen.join("/"));
        \\  const child = Object.create({ p: 1, a: 2 }); child.a = 3; child.q = 4;
        \\  const ks = []; for (const k in child) ks.push(k); out.push(ks.join("/"));
        \\  const arr = [5, 6]; arr.x = 1; const ak = []; for (const k in arr) ak.push(k); out.push(ak.join("/"));
        \\  let n = 0; for (const k in { x: 1, y: 2 }) n += k.length; out.push(n);
        \\}
        \\print(out.join(" | "));
    ,
        \\7/a/c | a/q/p | 0/1/x | 2 | 7/a/c | a/q/p | 0/1/x | 2
        \\
    );
}

test "resident iterator_close pops records with nothing to call" {
    try helpers.expectPrints(
        \\const out = [];
        \\function mk(ret) { let i = 0; const it = { next() { return { value: i++, done: i > 5 }; } }; if (ret) Object.assign(it, ret); return { [Symbol.iterator]() { return it; } }; }
        \\for (let r = 0; r < 2; r++) {
        \\  for (const x of [1, 2, 3]) { if (x === 2) break; }
        \\  const [a, b] = [7, 8, 9]; out.push(a + b);
        \\  for (const v of mk({ return() { out.push("ret"); return {}; } })) { if (v === 1) break; }
        \\  for (const v of mk({ return: null })) { if (v === 1) break; } out.push("nullret");
        \\  for (const v of mk(Object.defineProperty({}, "return", { get() { out.push("getter"); return undefined; } }))) { if (v === 0) break; }
        \\  function* g() { try { yield 1; yield 2; } finally { out.push("gfin"); } } for (const v of g()) break;
        \\  try { for (const v of mk({ return() { out.push("ret2"); return {}; } })) throw new Error("e"); } catch (e) { out.push(e.message); }
        \\  const [p] = new Set([4, 5]); const [q, ...rest] = "xyz"; out.push(p, q, rest.join(""));
        \\}
        \\print(out.join(","));
    ,
        \\15,ret,nullret,gfin,ret2,e,4,x,yz,15,ret,nullret,gfin,ret2,e,4,x,yz
        \\
    );
}

test "resident check_ctor passes construct calls and defers plain calls" {
    try helpers.expectPrints(
        \\const out = [];
        \\class A { constructor(x) { this.x = x; } } class B extends A { constructor() { super(2); } }
        \\for (let i = 0; i < 3; i++) { out.push(new A(i).x, new B().x); try { A(1); } catch (e) { out.push(e.constructor.name); } }
        \\try { Reflect.apply(B, {}, []); } catch (e) { out.push(e.constructor.name); }
        \\out.push(Reflect.construct(A, [9]).x);
        \\print(out.join(","));
    ,
        \\0,2,TypeError,1,2,TypeError,2,2,TypeError,TypeError,9
        \\
    );
}

test "for-of over a Map or Set with its intrinsic iterator method builds the iterator directly" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const st = new Set([1, 2, 3]), m = new Map([["a", 1], ["b", 2]]);
        \\for (let r = 0; r < 2; r++) {
        \\  let s = ""; for (const x of st) { s += x; if (x === 1) st.add(4); } out.push(s); st.delete(4);
        \\  let t = ""; for (const [k, v] of m) t += k + v; out.push(t);
        \\}
        \\class S2 extends Set {} let u = ""; for (const x of new S2([7, 8])) u += x; out.push(u);
        \\const origMapIt = Map.prototype[Symbol.iterator];
        \\Map.prototype[Symbol.iterator] = Map.prototype.keys; let mk = ""; for (const k of m) mk += k; out.push(mk);
        \\Map.prototype[Symbol.iterator] = origMapIt;
        \\const origSetIt = Set.prototype[Symbol.iterator];
        \\Set.prototype[Symbol.iterator] = Map.prototype.entries; try { for (const x of st) out.push(x); } catch (e) { out.push(e.constructor.name); }
        \\Set.prototype[Symbol.iterator] = origSetIt;
        \\st[Symbol.iterator] = function* () { yield "own"; }; for (const x of st) out.push(x);
        \\print(out.join(","));
    ,
        \\1234,a1b2,1234,a1b2,78,ab,TypeError,own
        \\
    );
}

test "String.prototype.match reads pristine RegExp flags from the compiled pattern" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\for (let r = 0; r < 2; r++) {
        \\  out.push(JSON.stringify("a1b22".match(/\d+/)), JSON.stringify("a1b22".match(/\d+/g)), JSON.stringify("\u{1F600}x\u{1F600}".match(/(?:)/gu)), JSON.stringify("abc".match(/z/g)));
        \\  const own = /b/g; Object.defineProperty(own, "flags", { value: "" }); out.push(JSON.stringify("abcb".match(own)));
        \\}
        \\const desc = Object.getOwnPropertyDescriptor(RegExp.prototype, "flags");
        \\Object.defineProperty(RegExp.prototype, "flags", { get() { out.push("flags-get"); return ""; }, configurable: true });
        \\out.push(JSON.stringify("x1y2".match(/\d/g)));
        \\Object.defineProperty(RegExp.prototype, "flags", desc);
        \\class R2 extends RegExp { exec(s) { out.push("sub-exec"); return super.exec(s); } }
        \\out.push(JSON.stringify("q9".match(new R2("\\d"))));
        \\print(out.join(" | "));
    ,
        \\["1"] | ["1","22"] | ["","","",""] | null | ["b"] | ["1"] | ["1","22"] | ["","","",""] | null | ["b"] | flags-get | ["1"] | sub-exec | ["9"]
        \\
    );
}

test "join of flat strings with wide elements builds the UTF-16 result directly" {
    try helpers.expectPrints(
        \\const out = [];
        \\const a = ["\u{1F0A1}", "x", "", "é", "中文", "\u{1F600}"];
        \\for (let r = 0; r < 2; r++) {
        \\  for (const sep of ["", ",", " - "]) { const j = a.join(sep); out.push(j.length, [...j].length, j.codePointAt(0).toString(16), j === a.reduce((p, c, i) => i ? p + sep + c : c, "")); }
        \\}
        \\out.push(["中"].join("|"), ["a", "b"].join("中"), [1, "中", null].join("/"));
        \\print(out.join(","));
    ,
        \\8,6,1f0a1,true,13,11,1f0a1,true,23,21,1f0a1,true,8,6,1f0a1,true,13,11,1f0a1,true,23,21,1f0a1,true,中,a中b,1/中/
        \\
    );
}

test "f.call on a managed native f calls it in place and keeps the call frame" {
    try helpers.expectPrints(
        \\const out = [];
        \\const hop = Object.prototype.hasOwnProperty, o = { a: 1 };
        \\for (let i = 0; i < 3; i++) out.push(hop.call(o, "a"), hop.call(o, "b"), Math.max.call(null, 3, i), String.prototype.slice.call("hello", 1, 3), Array.prototype.join.call([1, 2], "-"));
        \\try { hop.call(null, "x"); } catch (e) { out.push(e.constructor.name + ":" + e.message + "|" + e.stack.split("\n").slice(0, 2).map(s => s.trim().split(" (")[0]).join("/")); }
        \\try { String.prototype.at.call(Symbol()); } catch (e) { out.push(e.constructor.name); }
        \\out.push(Function.prototype.call.call(Math.min, null, 4, 2));
        \\function strictReceiver() { "use strict"; return this; }
        \\out.push(Math.max.call(), strictReceiver.call() === undefined, strictReceiver.call(o) === o);
        \\print(out.join(","));
    ,
        \\true,false,3,el,1-2,true,false,3,el,1-2,true,false,3,el,1-2,TypeError:cannot convert undefined or null to object|at hasOwnProperty/at call,TypeError,2,-Infinity,true,true
        \\
    );
}

test "integer toString in power-of-two radices matches the division loop" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (const n of [0, -0, 1, 255, -256, 2 ** 52 + 1, 9007199254740991, 12345678]) for (const r of [2, 4, 8, 16, 32, 3, 36]) out.push(n.toString(r));
        \\print(out.join(","));
    ,
        \\0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,11111111,3333,377,ff,7v,100110,73,-100000000,-10000,-400,-100,-80,-100111,-74,10000000000000000000000000000000000000000000000000001,100000000000000000000000001,200000000000000001,10000000000001,40000000001,210212120220220211102011121012022,18ce53un18h,11111111111111111111111111111111111111111111111111111,133333333333333333333333333,377777777777777777,1fffffffffffff,7vvvvvvvvvv,1121202011211211122211100012101111,2gosa7pa2gv,101111000110000101001110,233012011032,57060516,bc614e,booae,212020020002100,7clzi
        \\
    );
}

test "toUpperCase/toLowerCase managed bodies keep coercion and errors" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (let i = 0; i < 2; i++) out.push("Hello".toUpperCase(), "ÀÉ ß İ".toLowerCase(), "straße".toUpperCase(), String.prototype.toUpperCase.call(12), String.prototype.toLowerCase.call({ toString() { return "OBJ"; } }));
        \\for (const v of [null, undefined]) { try { String.prototype.toUpperCase.call(v); } catch (e) { out.push(e.constructor.name); } }
        \\try { String.prototype.toLowerCase.call(Symbol()); } catch (e) { out.push(e.constructor.name); }
        \\print(out.join(","));
    ,
        \\HELLO,àé ß i̇,STRASSE,12,obj,HELLO,àé ß i̇,STRASSE,12,obj,TypeError,TypeError,TypeError
        \\
    );
}

test "String.raw and String.fromCodePoint managed bodies keep their errors" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (let i = 0; i < 2; i++) { out.push(String.raw`a\n${i}b${"x"}`, String.raw({ raw: ["x", "y", "z"] }, 1, 2, 3), String.raw({ raw: "abc" }, "-", "+"), String.fromCodePoint(65, 0x1F600).length, String.fromCodePoint()); }
        \\for (const bad of [[-1], [1.5], [0x110000], [NaN]]) { try { String.fromCodePoint(...bad); } catch (e) { out.push(e.constructor.name); } }
        \\try { String.raw(); } catch (e) { out.push(e.constructor.name); }
        \\try { String.raw({}); } catch (e) { out.push(e.constructor.name); }
        \\print(out.join(","));
    ,
        \\a\n0bx,x1y2z,a-b+c,3,,a\n1bx,x1y2z,a-b+c,3,,RangeError,RangeError,RangeError,RangeError,TypeError,TypeError
        \\
    );
}

test "exact-args leaf returns with leftover operands take the leaf epilogue" {
    try helpers.expectPrints(
        \\const out = [];
        \\let n = 0;
        \\const fns = []; for (let i = 0; i < 4; i++) fns.push(() => { n += i; });
        \\function sw(a) { switch (a) { case 1: return "one"; case 2: return "two"; } }
        \\function lastExpr(a, b) { a + b; }
        \\function cond(a) { return a > 2; }
        \\for (let k = 0; k < 3000; k++) { fns[k & 3](); }
        \\out.push(n);
        \\let acc = ""; for (let k = 0; k < 6; k++) acc += sw(k & 3) + "|" + lastExpr(k, 1) + "|" + (cond(k) ? "T" : "F") + ";";
        \\out.push(acc);
        \\const mk = x => () => { x.v++; }; const o = { v: 0 }; const inc = mk(o); for (let k = 0; k < 100; k++) inc(); out.push(o.v);
        \\print(out.join(" "));
    ,
        \\4500 undefined|undefined|F;one|undefined|F;two|undefined|F;undefined|undefined|T;undefined|undefined|T;one|undefined|T; 100
        \\
    );
}

test "pristine-RegExp checks notice prototype changes after their slots are cached" {
    try helpers.expectPrintsFresh(
        \\const out = [];
        \\const m = () => JSON.stringify("a1b2".match(/\d/g)) + "/" + JSON.stringify("a1b2".match(/\d/)) + "/" + "a1b2".replace(/\d/g, "#") + "/" + /\d/.test("x9") + "/" + "a1b2".search(/\d/) + "/" + "a,b".split(/,/).length;
        \\for (let i = 0; i < 3; i++) out.push(m());
        \\const gdesc = Object.getOwnPropertyDescriptor(RegExp.prototype, "global");
        \\Object.defineProperty(RegExp.prototype, "global", { get() { out.push("g?"); return gdesc.get.call(this); }, configurable: true });
        \\out.push(m());
        \\Object.defineProperty(RegExp.prototype, "global", gdesc);
        \\out.push(m());
        \\const exec = RegExp.prototype.exec; delete RegExp.prototype.exec;
        \\try { out.push(m()); } catch (e) { out.push(e.constructor.name); }
        \\RegExp.prototype.exec = function (s) { out.push("x"); return exec.call(this, s); };
        \\out.push(m());
        \\RegExp.prototype.exec = exec; out.push(m());
        \\const own = /\d/g; own.exec = function (s) { out.push("own"); return exec.call(this, s); }; out.push(JSON.stringify("q7".match(own)));
        \\print(out.join(" | "));
    ,
        \\["1","2"]/["1"]/a#b#/true/1/2 | ["1","2"]/["1"]/a#b#/true/1/2 | ["1","2"]/["1"]/a#b#/true/1/2 | g? | g? | g? | g? | ["1","2"]/["1"]/a#b#/true/1/2 | ["1","2"]/["1"]/a#b#/true/1/2 | ["1","2"]/["1"]/a#b#/true/1/2 | x | x | x | x | x | x | x | x | x | x | x | x | ["1","2"]/["1"]/a#b#/true/1/2 | ["1","2"]/["1"]/a#b#/true/1/2 | own | own | ["7"]
        \\
    );
}

test "calls with missing arguments to leaf functions pad in the window" {
    try helpers.expectPrints(
        \\const out = [];
        \\function g(a, b) { return a + "/" + b; }
        \\function h(a, b, c) { b = (b | 0) + 1; return [a, b, c].join(); }
        \\const ar = (a, b) => a + (b === undefined ? "U" : b);
        \\function rec(n, acc) { return n === 0 ? (acc | 0) : rec(n - 1, (acc | 0) + n); }
        \\function strictF(a, b) { "use strict"; return typeof b; }
        \\for (let i = 0; i < 3; i++) out.push(g(i), h(i), h(i, 5), ar(i), rec(10), strictF(i), g.length, h(i, 2, 3));
        \\print(out.join(" "));
    ,
        \\0/undefined 0,1, 0,6, 0U 55 undefined 2 0,3,3 1/undefined 1,1, 1,6, 1U 55 undefined 2 1,3,3 2/undefined 2,1, 2,6, 2U 55 undefined 2 2,3,3
        \\
    );
}

test "method calls with missing arguments to leaf methods pad in the window" {
    try helpers.expectPrints(
        \\const out = [];
        \\const o = { v: 10, g(a, b) { return this.v + a + "/" + b; }, h(a, b, c) { return [a, b, c].length + (c === undefined ? "u" : c); } };
        \\class K { m(a, b) { return a + (b ?? "none"); } }
        \\const k = new K();
        \\for (let i = 0; i < 3; i++) out.push(o.g(i), o.h(i), o.h(), k.m(i), k.m(i, 9));
        \\print(out.join(" "));
    ,
        \\10/undefined 3u 3u 0none 9 11/undefined 3u 3u 1none 10 12/undefined 3u 3u 2none 11
        \\
    );
}

test "construct records resolved at compile time keep their behavior" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (let i = 0; i < 2; i++) {
        \\  out.push(new Map([[1, 2]]).get(1), new Set([3, 3, 4]).size, new WeakMap().has({}), new WeakSet().has({}), new Array(3).length, new Array(1, 2).join(), String(new String("s")), typeof new String(5), "abcab".match("b").index, "a.b".split(".").length);
        \\}
        \\try { new Array(-1); } catch (e) { out.push(e.constructor.name + ":" + e.message); }
        \\class M2 extends Map {} out.push(new M2([[5, 6]]).get(5));
        \\print(out.join(","));
    ,
        \\2,2,false,false,3,1,2,s,object,1,2,2,2,false,false,3,1,2,s,object,1,2,RangeError:invalid array length,6
        \\
    );
}

test "typed-array construction reads an own data prototype off its slot" {
    try helpers.expectPrints(
        \\const out = [];
        \\class F extends Float64Array { tag() { return "F"; } }
        \\function NoProto() {} NoProto.prototype = null;
        \\for (let i = 0; i < 2; i++) {
        \\  out.push(Object.getPrototypeOf(new Float64Array(2)) === Float64Array.prototype, new F(3).tag(), new F(3).length);
        \\  out.push(Object.getPrototypeOf(Reflect.construct(Uint8Array, [1], NoProto)) === Uint8Array.prototype);
        \\  const P = new Proxy(F, { get(t, k, r) { if (k === "prototype") out.push("trap"); return Reflect.get(t, k, r); } });
        \\  out.push(Reflect.construct(Int8Array, [1], P).tag());
        \\}
        \\print(out.join(","));
    ,
        \\true,F,3,true,trap,F,true,F,3,true,trap,F
        \\
    );
}

test "bound-function calls push the rewritten target call in the handler" {
    try helpers.expectPrints(
        \\const out = [];
        \\function g(a, b) { return (this && this.tag) + ":" + a + ":" + b; }
        \\const o = { tag: "T" };
        \\const b0 = g.bind(o), b1 = g.bind(o, 1), b2 = b1.bind(null, 2), bn = Math.max.bind(null, 5);
        \\const arrow = ((x) => x * 2).bind(null);
        \\for (let i = 0; i < 3; i++) out.push(b0(i, 9), b1(i), b2(), bn(i, 7), arrow(i));
        \\function C(x) { this.x = x; } const BC = C.bind(null, 4); out.push(new BC().x);
        \\function thrower() { throw new Error("boom"); } const bt = thrower.bind(null);
        \\try { bt(); } catch (e) { out.push(e.message + "|" + e.stack.split("\n")[0].trim().split(" (")[0]); }
        \\print(out.join(" "));
    ,
        \\T:0:9 T:1:0 T:1:2 7 0 T:1:9 T:1:1 T:1:2 7 2 T:2:9 T:1:2 T:1:2 7 4 4 boom|at thrower
        \\
    );
}

test "Reflect.set onto an Array receiver writes dense elements and appends in place" {
    try helpers.expectPrints(
        \\const out = [];
        \\const mk = (raw) => new Proxy(raw, { set(t, k, v, r) { return Reflect.set(t, k, v, r); } });
        \\for (let r = 0; r < 2; r++) {
        \\  const raw = [1, 2], p = mk(raw);
        \\  p.push(3); p[0] = 9; p[5] = 6; p.length = 4; p.length = 4; p.unshift(0);
        \\  out.push(JSON.stringify(raw), raw.length);
        \\}
        \\const fr = Object.freeze([1]); const pf = mk(fr); out.push(Reflect.set(pf, 0, 5, pf), Reflect.set(pf, 1, 5, pf), JSON.stringify(fr));
        \\const ro = [1, 2]; Object.defineProperty(ro, "length", { writable: false }); const pr = mk(ro);
        \\out.push(Reflect.set(pr, "length", 2, pr), Reflect.set(pr, 2, 7, pr), JSON.stringify(ro));
        \\const nc = [1]; Object.defineProperty(nc, 0, { value: 1, writable: false }); out.push(Reflect.set(mk(nc), 0, 2, mk(nc)), nc[0]);
        \\const traced = new Proxy([1], { defineProperty(t, k, d) { out.push("def:" + k); return Reflect.defineProperty(t, k, d); } });
        \\out.push(Reflect.set([], 0, 4, traced), traced[0]);
        \\print(out.join(" "));
    ,
        \\[0,9,2,3,null] 5 [0,9,2,3,null] 5 false false [1] false false [1,2] false 1 def:0 true 4
        \\
    );
}

test "Reflect.set onto an absent key of a plain receiver appends the data property" {
    try helpers.expectPrints(
        \\const out = [];
        \\const o = {}; out.push(Reflect.set(o, "a", 1), JSON.stringify(Object.getOwnPropertyDescriptor(o, "a")));
        \\const ne = Object.preventExtensions({}); out.push(Reflect.set(ne, "a", 1), "a" in ne);
        \\const s = Symbol("s"), os = {}; out.push(Reflect.set(os, s, 2), os[s]);
        \\const r = {}, t = {}; out.push(Reflect.set(t, "q", 5, r), r.q, t.q);
        \\const ord = {}; Reflect.set(ord, "b", 2); Reflect.set(ord, "1", 1); Reflect.set(ord, "0", 0); out.push(Object.keys(ord).join());
        \\const d = new Proxy({}, { deleteProperty(t, k) { return delete t[k]; } });
        \\for (let i = 0; i < 3; i++) { d.x = i; out.push(d.x, delete d.x, "x" in d); }
        \\const traced = new Proxy({}, { defineProperty(t, k, desc) { out.push("def:" + k); return Reflect.defineProperty(t, k, desc); } });
        \\out.push(Reflect.set({}, "z", 4, traced), traced.z);
        \\print(out.join(" "));
    ,
        \\true {"value":1,"writable":true,"enumerable":true,"configurable":true} false false true 2 true 5  0,1,b 0 true false 1 true false 2 true false def:z true 4
        \\
    );
}

test "deleting the last dense Array element leaves a tail hole" {
    try helpers.expectPrints(
        \\const out = [];
        \\let a = [1, 2, 3]; out.push(delete a[2], a.length, 2 in a, JSON.stringify(a), Object.keys(a).join());
        \\a.push(9); out.push(JSON.stringify(a), Object.keys(a).join());
        \\let b = [1, 2, 3]; delete b[2]; delete b[1]; delete b[0]; out.push(b.length, Object.keys(b).length); b[0] = 5; out.push(JSON.stringify(b));
        \\let c = [1, 2, 3]; Object.setPrototypeOf(c, Object.assign(Object.create(Array.prototype), { 2: "P" })); delete c[2]; out.push(c[2], c.hasOwnProperty(2), c.indexOf("P"));
        \\let d = [1, 2, 3]; delete d[2]; d.length = 1; out.push(JSON.stringify(d)); d.length = 5; d[4] = 1; out.push(JSON.stringify(d));
        \\const h = { get(t, k, r) { return Reflect.get(t, k, r); }, set(t, k, v, r) { return Reflect.set(t, k, v, r); }, has(t, k) { return Reflect.has(t, k); }, deleteProperty(t, k) { return Reflect.deleteProperty(t, k); } };
        \\let raw = [1, 2, 3, 4, 5]; const p = new Proxy(raw, h); out.push(p.shift(), p.shift(), JSON.stringify(raw)); p.unshift(0); p.splice(1, 2); out.push(JSON.stringify(raw), p.pop(), JSON.stringify(raw));
        \\let s = [1, 2, 3]; delete s[2]; s.sort((x, y) => y - x); out.push(JSON.stringify(s), String([1, 2, 3].reverse()));
        \\function args() { delete arguments[arguments.length - 1]; return [arguments.length, 2 in arguments].join("/"); } out.push(args(1, 2, 3));
        \\print(out.join(" "));
    ,
        \\true 3 false [1,2,null] 0,1 [1,2,null,9] 0,1,3 3 0 [5,null,null] P false 2 [1] [1,null,null,null,1] 1 2 [3,4,5] [0,5] 5 [0] [2,1,null] 3,2,1 3/false
        \\
    );
}

test "Proxy ownKeys reads a dense Array trap result and validates it" {
    try helpers.expectPrints(
        \\const out = []; const T = (f) => { try { out.push(String(f())); } catch (e) { out.push(e.constructor.name); } };
        \\const mk = (t, r) => new Proxy(t, { ownKeys() { return r; } });
        \\T(() => Object.keys(mk({ a: 1, b: 2 }, ["b", "a"])).join()); T(() => Object.keys(mk({ a: 1 }, ["a", "a"])).join());
        \\T(() => Object.keys(mk({ a: 1 }, [1])).join()); T(() => Object.keys(mk({ a: 1 }, [, "a"])).join());
        \\T(() => Object.getOwnPropertyNames(mk({ x: 1, y: 2 }, { length: 2, 0: "x", get 1() { out.push("g"); return "y"; } })).join());
        \\const ne = Object.preventExtensions({ a: 1 }); T(() => Object.keys(mk(ne, ["a"])).join()); T(() => Object.keys(mk(ne, ["a", "b"])).join());
        \\const nc = {}; Object.defineProperty(nc, "k", { value: 1 }); T(() => Object.getOwnPropertyNames(mk(nc, [])).join());
        \\class A extends Array {} const a = new A(); a.push("a", "b"); T(() => Object.keys(mk({ a: 1, b: 1 }, a)).join());
        \\T(() => Object.keys(mk({ a: 1 }, new Proxy(["a"], {}))).join());
        \\const big = []; for (let i = 0; i < 100; i++) big.push("k" + i); const bo = {}; for (const k of big) bo[k] = 1;
        \\T(() => Object.keys(mk(bo, big)).length); T(() => Reflect.ownKeys(bo).length); T(() => Object.entries(mk({ a: 1, b: 2 }, ["b", "a"])).join("|"));
        \\print(out.join(" "));
    ,
        \\b,a TypeError TypeError TypeError g x,y a TypeError TypeError a,b a 100 100 b,2|a,1
        \\
    );
}

test "in on a Proxy runs a bytecode has trap inline and checks its invariants" {
    try helpers.expectPrints(
        \\const out = []; const T = (f) => { try { out.push(String(f())); } catch (e) { out.push(e.constructor.name); } };
        \\const log = []; const p = new Proxy({ a: 1 }, { has(t, k) { log.push(typeof k + ":" + String(k)); return k in t; } });
        \\const s = Symbol("s"); T(() => "a" in p); T(() => "b" in p); T(() => 0 in p); T(() => s in p); T(() => ("z" + 1) in p);
        \\out.push(log.join(","));
        \\const nc = {}; Object.defineProperty(nc, "k", { value: 1 }); T(() => "k" in new Proxy(nc, { has() { return false; } }));
        \\const ne = Object.preventExtensions({ k: 1 }); T(() => "k" in new Proxy(ne, { has() { return 0; } })); T(() => "q" in new Proxy(ne, { has() { return 0; } }));
        \\T(() => "k" in new Proxy({}, { has() { throw new RangeError("x"); } })); T(() => "k" in new Proxy({}, { has() { return "yes"; } }));
        \\const r = Proxy.revocable({}, { has() { return true; } }); r.revoke(); T(() => "k" in r.proxy);
        \\const self = Proxy.revocable({}, { has(t, k) { self.revoke(); return false; } }); T(() => "k" in self.proxy);
        \\T(() => "k" in new Proxy({}, { has: (t, k) => k === "k" })); T(() => "k" in new Proxy({}, { has: Reflect.has }));
        \\let depth = 0; const rec = new Proxy({}, { has(t, k) { depth++; return depth < 200 ? (k in rec) : true; } }); T(() => ("k" in rec) + ":" + depth);
        \\print(out.join(" "));
    ,
        \\true false false false false string:a,string:b,string:0,symbol:Symbol(s),string:z1 TypeError TypeError false RangeError true TypeError false true false true:200
        \\
    );
}

test "Array fill writes a dense range in slices, filling tail holes" {
    try helpers.expectPrints(
        \\const out = []; const J = (x) => JSON.stringify(x);
        \\out.push(J(new Array(5).fill(7)), J(new Array(5).fill(7, 2, 4)), J([1, 2, 3].fill(0, 1)), J([1, 2, 3].fill(9, -2)), J([].fill(1)));
        \\let a = new Array(4); a.fill("x", 0, 2); out.push(J(a), a.length, 3 in a);
        \\let b = [1, 2]; b.length = 6; b.fill(5, 1); out.push(J(b));
        \\const o = {}; let c = new Array(100000).fill(o); out.push(c.length, c[99999] === o, c[65536] === o, Object.keys(c).length);
        \\try { Object.freeze([1, 2]).fill(0); } catch (e) { out.push(e.constructor.name); }
        \\let d = new Array(3); Object.preventExtensions(d); try { d.fill(1); } catch (e) { out.push(e.constructor.name, J(d)); }
        \\class A extends Array {} let e = new A(3).fill(2); out.push(J(e), e instanceof A);
        \\print(out.join(" "));
    ,
        \\[7,7,7,7,7] [null,null,7,7,null] [1,0,0] [1,9,9] [] ["x","x",null,null] 4 false [1,5,5,5,5,5] 100000 true true 100000 TypeError TypeError [null,null,null] [2,2,2] true
        \\
    );
}

test "strict methods without an arguments object take the exact method frame" {
    try helpers.expectPrintsFresh(
        \\"use strict";
        \\const out = [];
        \\Number.prototype.kindOfThis = function () { return typeof this + ":" + (this + 1); };
        \\String.prototype.twiceThis = function (n) { return this + this + n; };
        \\out.push((5).kindOfThis(), "ab".twiceThis(1), "ab".twiceThis(1, 2, 3));
        \\class C { constructor() { this.v = 10; } add(a, b) { return this.v + a + b; } rec(n) { return n === 0 ? 0 : 1 + this.rec(n - 1); } boom(x) { if (x) throw new Error("boom"); return x; } }
        \\const c = new C();
        \\out.push(c.add(1, 2), c.add(1), c.add(1, 2, 3), c.rec(500));
        \\try { c.boom(1); } catch (e) { out.push(e.stack.split("\n")[0].trim().startsWith("at boom")); }
        \\const o = { f(a) { return this === o && a; } }; out.push(o.f(7), o.f.call(undefined, 1));
        \\print(out.join(" "));
    ,
        \\number:6 abab1 abab1 13 NaN 13 500 true 7 false
        \\
    );
}

test "plain tail calls to simple callees keep the plain-call this" {
    try helpers.expectPrints(
        \\var out = [];
        \\function sl() { return this === globalThis; } function sf() { "use strict"; return sl(); } out.push(sf());
        \\function st() { "use strict"; return this === undefined; } function sf2() { "use strict"; return st(); } out.push(sf2());
        \\function ar(a, b) { return arguments.length + ":" + a + ":" + b; } function af() { "use strict"; return ar(1); } out.push(af());
        \\function ev(x) { return eval("this === globalThis && x"); } function ef() { "use strict"; return ev(5); } out.push(ef());
        \\function sev(x) { "use strict"; return eval("this === undefined && x"); } function sef() { "use strict"; return sev(6); } out.push(sef());
        \\function pad(a, b, c) { "use strict"; return [a, b, c].join(); } function pf() { "use strict"; return pad(1); } out.push(pf());
        \\function deep(n) { "use strict"; return n === 0 ? "done" : deep(n - 1); } out.push(deep(100000));
        \\const arrow = (x) => x * 2; function arf() { "use strict"; return arrow(21); } out.push(arf());
        \\print(out.join(" "));
    ,
        \\true true 1:1:undefined 5 6 1,, done 42
        \\
    );
}

test "reading a hole of a fast Array walks a prototype chain without indexed properties to undefined" {
    try helpers.expectPrintsFresh(
        \\var out = []; var log = ""; var a = new Array(5); a[0] = 1; out.push(a[3], a[10], a[0]);
        \\Array.prototype[3] = "AP"; out.push(a[3]); delete Array.prototype[3];
        \\Object.defineProperty(Object.prototype, 4, { get() { log += "getter"; return "OP"; }, configurable: true }); var a4 = a[4]; delete Object.prototype[4]; out.push(a4);
        \\var b = new Array(3); Object.setPrototypeOf(b, { 1: "own-proto" }); out.push(b[1], b[2]);
        \\var c = new Array(3); Object.setPrototypeOf(c, new Proxy([], { get(t, k) { log += "trap:" + String(k); return "PX"; } })); out.push(c[1]);
        \\var d = [1, 2, 3]; d.length = 10; out.push(d[5], d[2]);
        \\class A extends Array {} var g = new A(3); out.push(g[1]); A.prototype[1] = "AP1"; out.push(g[1]);
        \\print(out.join(" ") + " " + log);
    ,
        \\  1 AP OP own-proto  PX  3  AP1 gettertrap:1
        \\
    );
}

test "closures share the realm's cached function shape without sharing mutations" {
    try helpers.expectPrints(
        \\var out = []; function mk() { return function (a, b) {}; } var f1 = mk(), f2 = mk();
        \\delete f1.name; Object.defineProperty(f2, "length", { value: 9 }); var f3 = mk();
        \\out.push(JSON.stringify([f1.name, f1.length, f2.name, f2.length, f3.name, f3.length]));
        \\out.push(JSON.stringify(Object.getOwnPropertyNames(f3)), JSON.stringify(Object.getOwnPropertyNames(() => 1)));
        \\f3.extra = 1; var f4 = mk(); out.push("extra" in f4, f4.prototype.constructor === f4);
        \\Object.setPrototypeOf(f4, null); var f5 = mk(); out.push(Object.getPrototypeOf(f5) === Function.prototype);
        \\function* g() {} out.push(JSON.stringify(Object.getOwnPropertyNames(g)), Object.getPrototypeOf(g) === Object.getPrototypeOf(function* () {}));
        \\print(out.join(" "));
    ,
        \\["",2,"",9,"",2] ["length","name","prototype"] ["length","name"] false true true ["length","name","prototype"] true
        \\
    );
}

test "resident stack permutations keep super member and destructuring targets in order" {
    try helpers.expectPrints(
        \\var out=[];
        \\class A { m(x){ return x+1; } get g(){ return this._g; } set g(v){ this._g=v; } }
        \\class B extends A {
        \\  m(x){ return super.m(x)*2; }
        \\  t(k){ super.g = 5; out.push(this._g); super.g += 2; out.push(this._g); var r = (super.g = 9); out.push(r, this._g);
        \\        super[k] = 1; out.push(this[k]); super[k] += 3; out.push(this[k]); super[k]++; out.push(this[k]); var q = super[k]++; out.push(q, this[k]);
        \\        var w = (super[k] += 10); out.push(w); return this; }
        \\}
        \\var b=new B(); out.push(b.m(3)); b.t('zz');
        \\var o={x:1, y:{}}; var k='p';
        \\({a: o.x, b: o[k]} = {a: 7, b: 8}); out.push(o.x, o.p);
        \\[o.y.q, o[k+'2'], ...o.rest] = [1,2,3,4]; out.push(o.y.q, o.p2, JSON.stringify(o.rest));
        \\var {[k]: v1, ...others} = {p: 5, q: 6, r: 7}; out.push(v1, JSON.stringify(others));
        \\var t={}; ({ ['a'+1]: t.u, b: t['v'] = 4 } = { a1: 'A' }); out.push(t.u, t.v);
        \\var arr=[]; [arr[0], arr[1]] = [arr[1] = 'z', 'y']; out.push(JSON.stringify(arr));
        \\for (const [i, {n}] of [[0,{n:'a'}],[1,{n:'b'}]]) out.push(i+n);
        \\print(out.join(' '));
    ,
        \\8 5 7 9 9 1 NaN NaN NaN NaN NaN 7 8 1 2 [3,4] 5 {"q":6,"r":7} A 4 ["z","y"] 0a 1b
        \\
    );
}

test "array callbacks with locals take the warm copied-argument frame" {
    try helpers.expectPrints(
        \\const out = []; const a = [1, 2, 3];
        \\let n = 0; a.forEach((x, i) => { let y = x * 2; n += y + i; }); out.push(n);
        \\out.push(a.map(function (x) { const t = x + 1; return t * this.k; }, { k: 10 }).join());
        \\out.push(a.filter(function (x) { var args = arguments; return args.length === 3 && x > 1; }).join());
        \\const fns = []; a.forEach((x) => { let c = x; fns.push(() => c); }); out.push(fns.map((f) => f()).join());
        \\try { a.forEach((x) => { let z = x; if (z === 2) throw new Error("at " + z); }); } catch (e) { out.push(e.message); }
        \\out.push(a.reduce((acc, x) => { let s = acc + x; return s; }, 0));
        \\print(out.join(" "));
    ,
        \\15 20,30,40 2,3 1,2,3 at 2 6
        \\
    );
}

test "derived constructors without an arguments snapshot take the simple constructor frame" {
    try helpers.expectPrints(
        \\var out=[]; const T=(f)=>{try{out.push(String(f()))}catch(e){out.push(e.constructor.name)}};
        \\class A { constructor(x){ this.x=x; this.nt=new.target.name; } }
        \\class B extends A { constructor(x,y){ super(x); this.y=y; } }
        \\T(()=>{ const b=new B(1,2); return [b.x,b.y,b.nt,b instanceof A].join(); });
        \\T(()=>{ const b=new B(1); return [b.x,b.y].join(); });
        \\T(()=>{ const b=new B(1,2,3); return [b.x,b.y].join(); });
        \\class C extends A { constructor(){ this.z=1; super(1); } } T(()=>new C().z);
        \\class D extends A { constructor(){ return {o:1}; } } T(()=>JSON.stringify(new D()));
        \\class E extends A { constructor(){ } } T(()=>new E());
        \\class F extends A { constructor(){ super(5); const g=()=>this.x; this.g=g(); } } T(()=>new F().g);
        \\class G extends A { constructor(a=7, ...r){ super(a); this.r=r.length; } } T(()=>{ const g=new G(undefined,1,2); return g.x+':'+g.r; });
        \\class H extends A { constructor(){ super(1); super(2); } } T(()=>new H());
        \\class I extends A { constructor(){ super(arguments.length); } } T(()=>new I(1,2,3).x);
        \\class J extends A { f=10; constructor(){ super(2); this.s=this.f+1; } } T(()=>{ const j=new J(); return j.f+':'+j.s; });
        \\function NT(){} T(()=>{ const r=Reflect.construct(B,[1,2],NT); return [Object.getPrototypeOf(r)===NT.prototype, r.nt].join(); });
        \\class K extends B { constructor(){ super(3,4); } } T(()=>{ const k=new K(); return [k.x,k.y,k.nt].join(); });
        \\class L extends Array { constructor(){ super(3); this.tag=1; } } T(()=>{ const l=new L(); return [l.length, l.tag, Array.isArray(l)].join(); });
        \\class M extends Error { constructor(m){ super(m); } } T(()=>{ const m=new M('msg'); return [m.message, m instanceof Error].join(); });
        \\class N extends A { constructor(){ try { super(1); throw new RangeError('x'); } catch(e) { this.caught=e.constructor.name; } } } T(()=>new N().caught);
        \\class O extends A { constructor(){ super(1); return undefined; } } T(()=>new O().x);
        \\class P2 extends A { constructor(){ super(1); return 5; } } T(()=>new P2());
        \\class Q extends A { constructor(){ const f=()=>super(9); f(); } } T(()=>new Q().x);
        \\let depth=0; class R2 extends A { constructor(n){ super(n); if (n>0) this.child=new R2(n-1); } } T(()=>{ let r=new R2(50), c=0; while(r.child){ r=r.child; c++; } return c; });
        \\T(()=>B(1));
        \\print(out.join(' '));
    ,
        \\1,2,B,true 1, 1,2 ReferenceError {"o":1} ReferenceError 5 7:2 ReferenceError 3 10:11 true,NT 3,4,K 3,1,true msg,true RangeError 1 TypeError 9 50 TypeError
        \\
    );
}

test "ToInt32 and ToUint32 of doubles below and above 2^63 reduce modulo 2^32" {
    try helpers.expectPrints(
        \\const vals = [0, -0, 0.5, -0.5, -1.5, 2147483648, -2147483649, 4294967295, 4294967297, -4294967297, 9007199254740994, -9007199254740994,
        \\  2 ** 62 + 2 ** 40, 2 ** 63 - 2 ** 11, 2 ** 63, -(2 ** 63), 2 ** 64 + 2 ** 13, 1e20, -1e20, Infinity, NaN, 5e-324, -3.7e9, 5e15 + 0.5];
        \\const i32 = new Int32Array(1), u32 = new Uint32Array(1), u16 = new Uint16Array(1), out = [];
        \\for (const v of vals) { i32[0] = v; u32[0] = v; u16[0] = v; out.push([v | 0, v >>> 0, ~v, v << 1, i32[0], u32[0], u16[0]].join(",")); }
        \\print(out.join(" "));
    ,
        \\0,0,-1,0,0,0,0 0,0,-1,0,0,0,0 0,0,-1,0,0,0,0 0,0,-1,0,0,0,0 -1,4294967295,0,-2,-1,4294967295,65535 -2147483648,2147483648,2147483647,0,-2147483648,2147483648,0 2147483647,2147483647,-2147483648,-2,2147483647,2147483647,65535 -1,4294967295,0,-2,-1,4294967295,65535 1,1,-2,2,1,1,1 -1,4294967295,0,-2,-1,4294967295,65535 2,2,-3,4,2,2,2 -2,4294967294,1,-4,-2,4294967294,65534 0,0,-1,0,0,0,0 -2048,4294965248,2047,-4096,-2048,4294965248,63488 0,0,-1,0,0,0,0 0,0,-1,0,0,0,0 8192,8192,-8193,16384,8192,8192,8192 1661992960,1661992960,-1661992961,-970981376,1661992960,1661992960,0 -1661992960,2632974336,1661992959,970981376,-1661992960,2632974336,0 0,0,-1,0,0,0,0 0,0,-1,0,0,0,0 0,0,-1,0,0,0,0 594967296,594967296,-594967297,1189934592,594967296,594967296,31488 937459712,937459712,-937459713,1874919424,937459712,937459712,32768
        \\
    );
}

test "String.fromCharCode reduces double code units modulo 2^16" {
    try helpers.expectPrints(
        \\print([65.7, -1, 65536 + 66, -65536 - 0.5, 1e20, -1e20, 2 ** 63 + 2 ** 20, NaN, Infinity, 4294967296 + 67, -0.9].map((x) => String.fromCharCode(x).charCodeAt(0)).join());
    ,
        \\65,65535,66,0,0,0,0,0,0,67,0
        \\
    );
}

test "Math.imul and Math.clz32 convert Number arguments directly" {
    try helpers.expectPrints(
        \\var v = [0, -0, 1.9, -1.9, 2 ** 31, 2 ** 32 + 5, -(2 ** 33) - 7, 1e20, NaN, Infinity, 0.5, 3e9];
        \\var out = []; for (var a of v) for (var b of [3, -1, 2 ** 31 - 1, 1.5, NaN]) out.push(Math.imul(a, b)); for (var a of v) out.push(Math.clz32(a));
        \\out.push(Math.imul({ valueOf() { out.push("vo"); return 2; } }, 3), Math.imul(2), Math.clz32()); print(out.join(","));
    ,
        \\0,0,0,0,0,0,0,0,0,0,3,-1,2147483647,1,0,-3,1,-2147483647,-1,0,-2147483648,-2147483648,-2147483648,-2147483648,0,15,-5,2147483643,5,0,-21,7,-2147483641,-7,0,691011584,-1661992960,-1661992960,1661992960,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,410065408,1294967296,1294967296,-1294967296,0,32,32,31,0,0,29,0,1,32,32,32,0,vo,6,0,32
        \\
    );
}

test "Number remainder matches fmod across signs, zeros, infinities and exponent gaps" {
    try helpers.expectPrints(
        \\var v = [0, -0, 1, -1, 7.5, -7.5, 0.1, 1e300, -1e300, 5e-324, 2.2250738585072014e-308, Infinity, -Infinity, NaN, 2 ** 53 + 2, 1e22];
        \\var out = []; for (var a of v) for (var b of v) { var r = a % b; out.push(Object.is(r, -0) ? "-0" : String(r)); }
        \\out.push(1e300 % 3, -1e300 % 7.25, 123456789012345.6 % 0.0173, (2 ** 60 + 4096) % 1.5);
        \\print(out.join(","));
    ,
        \\NaN,NaN,0,0,0,0,0,0,0,0,0,0,0,NaN,0,0,NaN,NaN,-0,-0,-0,-0,-0,-0,-0,-0,-0,-0,-0,NaN,-0,-0,NaN,NaN,0,0,1,1,0.09999999999999995,1,1,0,0,1,1,NaN,1,1,NaN,NaN,-0,-0,-1,-1,-0.09999999999999995,-1,-1,-0,-0,-1,-1,NaN,-1,-1,NaN,NaN,0.5,0.5,0,0,0.09999999999999959,7.5,7.5,0,0,7.5,7.5,NaN,7.5,7.5,NaN,NaN,-0.5,-0.5,-0,-0,-0.09999999999999959,-7.5,-7.5,-0,-0,-7.5,-7.5,NaN,-7.5,-7.5,NaN,NaN,0.1,0.1,0.1,0.1,0,0.1,0.1,0,0,0.1,0.1,NaN,0.1,0.1,NaN,NaN,0,0,0,0,0.00011215964963492975,0,0,0,0,1e+300,1e+300,NaN,1192454727768706,2.1963868654594005e+21,NaN,NaN,-0,-0,-0,-0,-0.00011215964963492975,-0,-0,-0,-0,-1e+300,-1e+300,NaN,-1192454727768706,-2.1963868654594005e+21,NaN,NaN,5e-324,5e-324,5e-324,5e-324,5e-324,5e-324,5e-324,0,5e-324,5e-324,5e-324,NaN,5e-324,5e-324,NaN,NaN,2.2250738585072014e-308,2.2250738585072014e-308,2.2250738585072014e-308,2.2250738585072014e-308,2.2250738585072014e-308,2.2250738585072014e-308,2.2250738585072014e-308,0,0,2.2250738585072014e-308,2.2250738585072014e-308,NaN,2.2250738585072014e-308,2.2250738585072014e-308,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,0,0,4,4,0.09999999999999992,9007199254740994,9007199254740994,0,0,9007199254740994,9007199254740994,NaN,0,9007199254740994,NaN,NaN,0,0,2.5,2.5,0.08768742176060307,1e+22,1e+22,0,0,1e+22,1e+22,NaN,221803689418338,0,0,-6.5,0.007988702011194851,0.5
        \\
    );
}

test "concatenating two long strings ropes them and reads back the same units" {
    try helpers.expectPrints(
        \\const a = "ab".repeat(400), b = "中".repeat(600); let t = a + b; t = t + 7; let u = "x".repeat(600) + a;
        \\print([t.length, t.charCodeAt(799), t.charCodeAt(800), t.slice(-3), t.indexOf("中"), u.length, u.endsWith("ab"), (u + b).length, JSON.stringify((a + a).slice(795, 805))].join());
    ,
        \\1401,98,20013,中中7,800,1400,true,2000,"bababababa"
        \\
    );
}

test "Math.hypot takes Number arguments directly and coerces others in order" {
    try helpers.expectPrints(
        \\var out = [Math.hypot(), Math.hypot(3, 4), Math.hypot(-3), Math.hypot(NaN, Infinity), Math.hypot(Infinity, NaN), Math.hypot(NaN, 1), Math.hypot(1e200, 1e200), Object.is(Math.hypot(-0, -0), 0), Math.hypot(3, "4"), Math.hypot(null, true), Math.hypot(undefined)];
        \\var log = []; out.push(Math.hypot({ valueOf() { log.push("a"); return 3; } }, { valueOf() { log.push("b"); return 4; } }), log.join()); print(out.join(","));
    ,
        \\0,5,3,Infinity,Infinity,NaN,1.414213562373095e+200,true,5,1,NaN,5,a,b
        \\
    );
}

test "new Date and Date getters take their direct arms with the same results" {
    try helpers.expectPrints(
        \\var out = []; out.push(new Date(0).getTime(), new Date(1.7e12 + 0.9).getTime(), new Date(NaN).getTime(), new Date(8.64e15 + 1).getTime(), Object.is(new Date(-0).getTime(), 0), new Date(Infinity).getTime(), new Date(true).getTime(), new Date(null).getTime());
        \\out.push(new Date(2020, 1, 29, 12, 30, 15, 500).getDate(), new Date(99, 0).getFullYear(), Object.getPrototypeOf(new Date(5)) === Date.prototype, new Date("2020-01-02T00:00:00Z").getTime());
        \\class D extends Date { tag() { return "t"; } } var d = new D(1000); out.push(d.getTime(), d.tag(), d instanceof D, Object.getPrototypeOf(Reflect.construct(Date, [2000], Object)) === Object.prototype);
        \\var ds = [new Date(0), new Date(1.7e12 + 12345), new Date(NaN), new Date(-1e12)];
        \\for (var x of ds) out.push([x.getTime(), x.valueOf(), x.getUTCFullYear(), x.getUTCMonth(), x.getUTCDate(), x.getUTCHours(), x.getUTCMinutes(), x.getUTCSeconds(), x.getUTCMilliseconds()].join(":"));
        \\try { Date.prototype.getTime.call({}); } catch (e) { out.push(e.constructor.name + ":" + e.message); }
        \\try { Date.prototype.getUTCDate.call(5); } catch (e) { out.push(e.constructor.name); }
        \\print(out.join(","));
    ,
        \\0,1700000000000,NaN,NaN,true,NaN,1,0,29,1999,true,1577923200000,1000,t,true,true,0:0:1970:0:1:0:0:0:0,1700000012345:1700000012345:2023:10:14:22:13:32:345,NaN:NaN:NaN:NaN:NaN:NaN:NaN:NaN:NaN,-1000000000000:-1000000000000:1938:3:24:22:13:20:0,TypeError:not a Date object,TypeError
        \\
    );
}

test "Date.UTC with Number fields and Date.now take their managed arms" {
    try helpers.expectPrints(
        \\var out=[Date.UTC(), Date.UTC(2020), Date.UTC(2020,1), Date.UTC(2020,1,29,23,59,59,999), Date.UTC(99,0), Date.UTC(NaN), Date.UTC(2020,0,1,0,0,0,0,'extra'), Date.UTC(2020,'3'), Date.UTC(1e20), Date.UTC(-271821,3,20), Date.UTC(275760,8,13,0,0,0,1), typeof Date.now(), Date.now()>1.6e12];
        \\var log=[]; out.push(Date.UTC({valueOf(){log.push('a');return 2000}}, {valueOf(){log.push('b');return 1}}), log.join('')); try { Date.UTC(1n); } catch(e) { out.push(e.constructor.name); }
        \\print(out.join(','));
    ,
        \\NaN,1577836800000,1580515200000,1583020799999,915148800000,NaN,1577836800000,1585699200000,NaN,-8640000000000000,NaN,number,true,949363200000,ab,TypeError
        \\
    );
}

test "typeof classifies symbols, BigInts and plain objects in the resident handler" {
    try helpers.expectPrints(
        \\var vals = [1, 1.5, "s", true, undefined, null, Symbol(), 10n, {}, [], function () {}, () => 1, class {}, new Proxy({}, {}), new Proxy(function () {}, {}), new Date(), /r/, new Map(), Math.max, Object.create(null), new (class extends Array {})(), Object(1n), Object(Symbol())];
        \\print(vals.map((v) => typeof v).join(","));
    ,
        \\number,number,string,boolean,undefined,object,symbol,bigint,object,object,function,function,function,object,function,object,object,object,function,object,object,object,object
        \\
    );
}

test "Array.from copies a hole-free fast Array densely when nothing can observe the iteration" {
    try helpers.expectPrintsFresh(
        \\var out=[]; var J=JSON.stringify;
        \\out.push(J(Array.from([1,2,3])), J(Array.from([])), J(Array.from([1,,3])), J(Array.from([1,2],x=>x*2)), J(Array.from('ab')), J(Array.from({length:2,0:'a'})));
        \\var a=Array.from([1,2]); a.push(3); out.push(J(a), Object.getPrototypeOf(a)===Array.prototype);
        \\class M extends Array {} var m=M.from([1,2]); out.push(m instanceof M, m.length);
        \\var b=[1,2,3]; b[Symbol.iterator]=function*(){ yield 9; }; out.push(J(Array.from(b)));
        \\var it=Object.getPrototypeOf([][Symbol.iterator]()); var nx=it.next; it.next=function(){ var r=nx.call(this); if(!r.done) r.value=r.value*10; return r; }; out.push(J(Array.from([1,2]))); it.next=nx;
        \\out.push(J(Array.from(new Proxy([1,2],{}))), J(Array.from(new Set([3,4]))));
        \\(function(){ out.push(J(Array.from(arguments))); })(5,6);
        \\var big=[]; for (var i=0;i<1000;i++) big.push({i}); var cb=Array.from(big); out.push(cb.length, cb[999].i, cb[0]===big[0]);
        \\out.push(J(Array.from.call(Object,[1,2])));
        \\print(out.join(' '));
        \\var OrigArray=Array; var F=function(){ this.made=true; }; globalThis.Array=F; F.from=OrigArray.from; var r=F.from([1,2]); print(r.made===true, r instanceof F, r.length); globalThis.Array=OrigArray;
        \\var it2=[][Symbol.iterator]().__proto__; var nx2=it2.next; it2.next=function(){ var r=nx2.call(this); if(!r.done) r.value=-r.value; return r; }; print(JSON.stringify(Array.from([1,2]))); it2.next=nx2;
    ,
        \\[1,2,3] [] [1,null,3] [2,4] ["a","b"] ["a",null] [1,2,3] true true 2 [9] [10,20] [1,2] [3,4] [5,6] 1000 999 true {"0":1,"1":2,"length":2}
        \\true true 2
        \\[-1,-2]
        \\
    );
}

test "property descriptor objects define their fields as plain data appends" {
    try helpers.expectPrintsFresh(
        \\var o={a:1}; Object.defineProperty(o,'b',{get(){return 2},enumerable:false,configurable:true}); Object.defineProperty(o,'c',{value:3,writable:false});
        \\var J=JSON.stringify, out=[]; for (var k of ['a','b','c','zz']) { var d=Object.getOwnPropertyDescriptor(o,k); out.push(d===undefined?'u':Object.keys(d).join('|')+'='+J(Object.getOwnPropertyDescriptor(d,Object.keys(d)[0]))); }
        \\Object.defineProperty(Object.prototype,'value',{set(v){out.push('SETTER')},configurable:true}); out.push(Object.getOwnPropertyDescriptor(o,'a').value); delete Object.prototype.value;
        \\out.push(J(Object.getOwnPropertyDescriptors({x:1,get y(){return 1}})));
        \\print(out.join(' '));
    ,
        \\value|writable|enumerable|configurable={"value":1,"writable":true,"enumerable":true,"configurable":true} get|set|enumerable|configurable={"writable":true,"enumerable":true,"configurable":true} value|writable|enumerable|configurable={"value":3,"writable":true,"enumerable":true,"configurable":true} u 1 {"x":{"value":1,"writable":true,"enumerable":true,"configurable":true},"y":{"enumerable":true,"configurable":true}}
        \\
    );
}

test "String called on a Number, String or Boolean converts at the call site" {
    try helpers.expectPrints(
        \\var out=[String(5),String(-0),String(1.5e21),String(NaN),String('ab'),String(true),String(),String(undefined),String(null),String(Symbol('q')),String({toString(){return 'T'}}),String([1,2]),String(10n)];
        \\var S=String; out.push(S(7)+'', typeof String(3)); print(out.join(','));
    ,
        \\5,0,1.5e+21,NaN,ab,true,,undefined,null,Symbol(q),T,1,2,10,7,string
        \\
    );
}

test "Boolean called with one argument is ToBoolean at the call site" {
    try helpers.expectPrints(
        \\var out = [0, 1, -0, NaN, "", "a", null, undefined, {}, [], Symbol(), 0n, 1n, function () {}].map((x) => Boolean(x)); out.push(Boolean(), new Boolean(0) instanceof Boolean, typeof Boolean(1)); print(out.join(","));
    ,
        \\false,true,false,false,false,true,false,false,true,true,true,false,true,true,false,true,boolean
        \\
    );
}

test "RegExp exec on a flat input with an int32 lastIndex enters the compiled match directly" {
    try helpers.expectPrints(
        \\var out=[], J=JSON.stringify;
        \\var r=/a(b)?/g; out.push(J(r.exec("xab ab")), r.lastIndex, J(r.exec("xab ab")), r.lastIndex, J(r.exec("xab ab")), r.lastIndex);
        \\var y=/b/y; y.lastIndex=1; out.push(J(y.exec("abc")), y.lastIndex, J(y.exec("abc")), y.lastIndex);
        \\var p=/c/; p.lastIndex=5; out.push(J(p.exec("abc")), p.lastIndex);
        \\var n=/a/g; n.lastIndex=-3; out.push(J(n.exec("aa")), n.lastIndex); n.lastIndex=10; out.push(J(n.exec("aa")), n.lastIndex);
        \\var f=/a/g; f.lastIndex=1.5; out.push(J(f.exec("aaa")), f.lastIndex); f.lastIndex="1"; out.push(J(f.exec("aaa")), f.lastIndex);
        \\var g=/(?<w>\w+)-(\d)/dg; var m=g.exec("ab-1 cd-2"); out.push(J(m), m.index, m.groups.w, J(m.indices), g.lastIndex);
        \\var u=/\p{L}+/gu; out.push(J(u.exec("12αβγ")), u.lastIndex);
        \\var ro=/a/g; Object.defineProperty(ro,'lastIndex',{writable:false,value:0}); try { ro.exec("b"); out.push('no'); } catch(e){ out.push(e.constructor.name); }
        \\out.push(J(/x/.exec(123)), J(/2/.exec(123)));
        \\print(out.join(' '));
    ,
        \\["ab","b"] 3 ["ab","b"] 6 null 0 ["b"] 2 null 0 ["c"] 5 ["a"] 1 null 0 ["a"] 2 ["a"] 2 ["ab-1","ab","1"] 0 ab [[0,4],[0,2],[3,4]] 4 ["αβγ"] 5 TypeError null ["2"]
        \\
    );
}

test "for-of steps a sync generator with the intrinsic next from the resident handler" {
    try helpers.expectPrints(
        \\var out=[];
        \\function* g(n){ try { for(let i=0;i<n;i++) yield i; return 'R'; } finally { out.push('fin'+n); } }
        \\for (const x of g(3)) out.push(x);
        \\for (const x of g(5)) { if (x==2) break; out.push(x); }
        \\function* t(){ yield 1; throw new Error('boom'); }
        \\try { for (const x of t()) out.push(x); } catch(e){ out.push(e.message); }
        \\function* d(){ yield* g(2); yield 'd'; }
        \\for (const x of d()) out.push(x);
        \\var it=g(2); for (const x of it) out.push(x); out.push(JSON.stringify(it.next()));
        \\var self; function* re(){ try { self.next(); } catch(e) { out.push(e.constructor.name); } yield 1; } self=re(); for (const x of self) out.push(x);
        \\function* inner(){ yield 'a'; yield 'b'; } function* outer(){ for (const v of inner()) yield v+v; } out.push([...outer()].join());
        \\var cnt=0; for (const x of (function*(){ while(true) yield cnt++; })()) { if (x>3) break; }
        \\out.push(cnt);
        \\var gg=g(1); gg.next = function(){ out.push('own-next'); return {done:true}; }; for (const x of gg) out.push(x);
        \\function* ex(){ try { yield 1; yield 2; } catch(e){ out.push('caught '+e); } }
        \\var e1=ex(); for (const x of e1) { out.push(x); if (x==1) { try { e1.throw('T'); } catch(q){} } }
        \\print(out.join(','));
    ,
        \\0,1,2,fin3,0,1,fin5,1,boom,0,1,fin2,d,0,1,fin2,{"done":true},TypeError,1,aa,bb,5,own-next,1,caught T
        \\
    );
}

test "a started sync generator resumes on its resident run shells" {
    try helpers.expectPrints(
        \\var out=[];
        \\function* acc(){ var sum=0; var fs=[]; while(true){ var v=yield sum; if (v===undefined) break; sum+=v; fs.push(()=>sum); } return fs.map(f=>f()).join('/'); }
        \\var a=acc(); a.next(); for (let i=1;i<=4;i++) out.push(a.next(i).value); out.push(a.next().value);
        \\function* deep(){ function r(n){ return n==0?0:1+r(n-1); } for (let i=0;i<3;i++) yield r(200+i); }
        \\out.push([...deep()].join());
        \\function* tc(){ for (let i=0;;i++) { try { yield i; } catch(e) { out.push('c'+e+i); } } }
        \\var t=tc(); t.next(); t.next(); out.push(t.throw('X').value); out.push(t.next().value); out.push(JSON.stringify(t.return('R'))); out.push(JSON.stringify(t.next()));
        \\function* st(){ yield 1; yield 2; null.x; }
        \\var s=st(); s.next(); s.next(); try { s.next(); } catch(e){ out.push(e instanceof TypeError, /st/.test(e.stack)); } out.push(JSON.stringify(s.next()));
        \\function* ar(){ yield arguments.length; yield arguments[1]; arguments[1]='z'; yield arguments[1]; }
        \\out.push([...ar(1,'y',3)].join());
        \\function* fin(){ try { yield 1; yield 2; } finally { out.push('F'); } }
        \\var f=fin(); f.next(); f.next(); out.push(JSON.stringify(f.return(9)));
        \\var many=[]; for (let i=0;i<300;i++){ var g=(function*(){ yield i; yield i*2; })(); g.next(); many.push(g); } var ms=0; for (const g of many) ms+=g.next().value; out.push(ms);
        \\print(out.join(','));
    ,
        \\1,3,6,10,10/10/10/10,200,201,202,cX1,2,3,{"value":"R","done":true},{"done":true},true,true,{"done":true},3,y,z,F,{"value":9,"done":true},89700
        \\
    );
}

test "resident generator run shells survive collection between and during steps" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const baseline_call_depth = js.runtime.stack.call_depth;
    const baseline_stack_bytes = js.runtime.stack.bytecode_bytes;
    const baseline_arena_mark = js.runtime.vm_stack.mark();
    const result = try js.eval(
        \\function* mk(){ for (let i=0;i<20;i++) { const o={i, pad:new Array(50).fill(i)}; if (i%3==0) $262.gc(); yield o; } }
        \\let total=0;
        \\for (const o of mk()) { total+=o.pad[49]; if (o.i%4==0) $262.gc(); }
        \\assert.sameValue(total, 190);
        \\const it=mk(); it.next(); $262.gc(); assert.sameValue(it.next().value.pad[0], 1);
        \\let dropped=mk(); dropped.next(); dropped.next(); dropped=null; $262.gc();
    );
    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqual(baseline_call_depth, js.runtime.stack.call_depth);
    try std.testing.expectEqual(baseline_stack_bytes, js.runtime.stack.bytecode_bytes);
    try std.testing.expectEqual(baseline_arena_mark, js.runtime.vm_stack.mark());
}

test "a yield* step resumes the delegating generator on the lean path" {
    try helpers.expectPrints(
        \\var out=[];
        \\function* inner(){ var a=yield 1; out.push('a'+a); var b=yield 2; out.push('b'+b); return 'IR'; }
        \\function* outer(){ var r=yield* inner(); out.push('r'+r); var c=yield 3; out.push('c'+c); yield* [7,8]; }
        \\var o=outer(); for (let i=0;i<7;i++) out.push(JSON.stringify(o.next('v'+i)));
        \\function* deep(n){ if (n==0) { yield 'x'; yield 'y'; return; } yield* deep(n-1); yield n; }
        \\out.push([...deep(4)].join());
        \\var q=outer(); q.next(); q.next('p'); out.push(JSON.stringify(q.return('RR'))); out.push(JSON.stringify(q.next()));
        \\function* ti(){ try { yield 1; yield 2; } catch(e){ out.push('ic'+e); yield 'after'; } }
        \\function* to(){ yield* ti(); yield 'end'; }
        \\var w=to(); w.next(); w.next(); out.push(JSON.stringify(w.throw('E'))); out.push(JSON.stringify(w.next())); out.push(JSON.stringify(w.next()));
        \\print(out.join(' '));
    ,
        \\{"value":1,"done":false} av1 {"value":2,"done":false} bv2 rIR {"value":3,"done":false} cv3 {"value":7,"done":false} {"value":8,"done":false} {"done":true} {"done":true} x,y,1,2,3,4 ap {"value":"RR","done":true} {"done":true} icE {"value":"after","done":false} {"value":"end","done":false} {"done":true}
        \\
    );
}

test "for-of unwraps a yield* result on the realm result shape without observable reads" {
    try helpers.expectPrints(
        \\var out=[];
        \\function* leaf(n){ for(let i=0;i<n;i++) yield i; }
        \\function* wrap(g){ yield* g; }
        \\out.push([...wrap(wrap(leaf(4)))].join());
        \\var lit={ [Symbol.iterator](){ var i=0; return { next(){ i++; return i<3 ? {value:'L'+i, done:false} : {value:'end', done:true}; } }; } };
        \\for (const v of wrap(lit)) out.push(v);
        \\var acc={ [Symbol.iterator](){ var i=0; return { next(){ i++; return { get done(){ out.push('gd'+i); return i>2; }, get value(){ out.push('gv'+i); return i; } }; } }; } };
        \\for (const v of wrap(acc)) out.push(v);
        \\var tr={ [Symbol.iterator](){ var i=0; return { next(){ i++; var r={value:i, done:false}; if (i==2) r.done=1; return r; } }; } };
        \\for (const v of wrap(tr)) out.push('t'+v);
        \\var pr={ [Symbol.iterator](){ var i=0; return { next(){ i++; var r={value:i, done:false}; Object.defineProperty(r,'value',{get(){ out.push('pv'); return 'P'; }}); if (i>2) r.done=true; return r; } }; } };
        \\for (const v of wrap(pr)) out.push(v);
        \\print(out.join(' '));
    ,
        \\0,1,2,3 L1 L2 gd1 gd1 gv1 1 gd2 gd2 gv2 2 gd3 gv3 t1 pv P pv P pv
        \\
    );
}

test "a fresh generator parks at initial_yield directly with its parameters and captures" {
    try helpers.expectPrints(
        \\var out=[];
        \\function* p(a, b){ const f=()=>a+b; yield f(); a=10; yield f(); yield arguments.length + ':' + arguments[0]; }
        \\var i=p(1,2); out.push(i.next().value, i.next().value, i.next().value);
        \\function* d(a=5, {x}={x:7}){ yield a+x; }
        \\out.push(d().next().value, d(1,{x:2}).next().value);
        \\function* c(){ let v=0; const inc=()=>++v; yield inc; yield v; }
        \\var ci=c(); var fn=ci.next().value; fn(); fn(); out.push(ci.next().value);
        \\function* s(...r){ yield r.length; }
        \\out.push(s(1,2,3).next().value);
        \\var never=p(3,4); var lazy=d(9); out.push(typeof never.next, JSON.stringify(lazy.next()));
        \\function* th(){ yield this && this.k; } out.push(th.call({k:'K'}).next().value);
        \\print(out.join(','));
    ,
        \\3,12,2:10,12,3,2,3,function,{"value":16,"done":false},K
        \\
    );
}

test "block-cell BigInts survive collections that run between and during arithmetic" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const result = try js.eval(
        \\var keep=[]; var acc=1n;
        \\for (let i=1;i<200;i++){ acc = acc*BigInt(i) + 12345678901234567890n; if (i%17==0) keep.push(acc); if (i%50==0) $262.gc(); }
        \\var big = 1n << 40000n; var m = (big*3n + 7n) % (10n**30n);
        \\$262.gc();
        \\var s=0n; for (const k of keep) s ^= k % 1000000007n;
        \\assert.sameValue(String(s).length > 0, true);
        \\assert.sameValue(m, (((1n << 40000n)*3n + 7n) % (10n**30n)));
        \\assert.sameValue(keep.length, 11);
        \\assert.sameValue(keep[0] % 97n, keep[0] - (keep[0]/97n)*97n);
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "short BigInt shifts answer in place across counts, signs and the short range" {
    try helpers.expectPrints(
        \\var vals=[0n,1n,-1n,5n,-5n,123456789n,-123456789n,2n**40n,-(2n**40n),2n**62n-1n,-(2n**62n),2n**63n-1n,-(2n**63n)];
        \\var counts=[0n,1n,2n,31n,32n,61n,62n,63n,64n,100n,-1n,-2n,-62n,-63n,-64n,-100n,-(2n**63n),2n**63n-1n];
        \\var out=[];
        \\for (const v of vals) for (const c of counts) {
        \\  var a, b;
        \\  try { a = v << c; } catch (e) { a = e.constructor.name; }
        \\  try { b = v >> c; } catch (e) { b = e.constructor.name; }
        \\  out.push(String(a).length > 40 ? 'L'+String(a).length+':'+(a%1000003n) : String(a), String(b).length > 40 ? 'L'+String(b).length : String(b));
        \\}
        \\var h=0; for (const s of out) for (let i=0;i<s.length;i++) h = (h*31 + s.charCodeAt(i)) | 0;
        \\print(out.length, h, out.slice(0,40).join(' '));
    ,
        \\468 -362685865 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1 1 2 0
        \\
    );
}

test "heap BigInt arithmetic in the cold handlers keeps its errors observable" {
    try helpers.expectPrints(
        \\var out=[]; var big=2n**100n+3n, s=5n;
        \\function t(f){ try { out.push(String(f())); } catch(e){ out.push(e.constructor.name); } }
        \\t(()=>big/0n); t(()=>big%0n); t(()=>big>>>1n); t(()=>s>>>1n); t(()=>big**-1n); t(()=>big<<(2n**40n)); t(()=>big*big%97n);
        \\t(()=>big&-big); t(()=>big|7n); t(()=>big^big); t(()=>-big>>3n); t(()=>big<<-3n); t(()=>(-big)%7n); t(()=>big/(-7n)); t(()=>big**3n%1000n);
        \\t(()=>big+1); t(()=>big*1.5);
        \\var c=0; for (let i=0;i<1000;i++){ try { big/(BigInt(i%3)); } catch(e){ c++; } } out.push(c);
        \\print(out.join(','));
    ,
        \\RangeError,RangeError,TypeError,TypeError,RangeError,RangeError,70,1,1267650600228229401496703205383,0,-158456325028528675187087900673,158456325028528675187087900672,-5,-181092942889747057356671886482,939,TypeError,TypeError,334
        \\
    );
}

test "BigInt(int32) answers at the native call site and every other input keeps ToBigInt" {
    try helpers.expectPrints(
        \\var out=[]; function t(f){ try { out.push(String(f())); } catch(e){ out.push(e.constructor.name); } }
        \\t(()=>BigInt(5)); t(()=>BigInt(-1)); t(()=>BigInt(2147483647)); t(()=>BigInt(-2147483648)); t(()=>BigInt(-0)); t(()=>BigInt(1.5)); t(()=>BigInt(2**53));
        \\t(()=>BigInt('12')); t(()=>BigInt(true)); t(()=>BigInt()); t(()=>new BigInt(1)); t(()=>typeof BigInt(7));
        \\var o={BigInt}; t(()=>o.BigInt(9)); var B=BigInt; t(()=>B(3) + 1n); t(()=>BigInt.call(null, 4));
        \\var s=0n; for (let i=-5;i<5;i++) s += BigInt(i)*BigInt(i); out.push(String(s));
        \\print(out.join(','));
    ,
        \\5,-1,2147483647,-2147483648,0,RangeError,9007199254740992,12,1,TypeError,TypeError,bigint,9,4,4,85
        \\
    );
}

test "BigInt exponentiation squares instead of multiplying into one and keeps every edge case" {
    try helpers.expectPrints(
        \\var out=[]; var bases=[3n,-3n,7n,-12345678901234567890123n,(2n**70n)+1n,-(2n**130n)-5n,6n,10n];
        \\for (const b of bases) for (let e=0n;e<=70n;e+=1n) { const r=b**e; out.push(String(r%1000000007n)+':'+r.toString(16).length); }
        \\function t(f){ try { out.push(String(f())); } catch(e){ out.push(e.constructor.name); } }
        \\t(()=>3n**-1n); t(()=>0n**0n); t(()=>(-1n)**(2n**80n)); t(()=>2n**(2n**40n)); t(()=>(3n**200n)%97n);
        \\var h=0; for (const s of out) for (let i=0;i<s.length;i++) h=(h*31+s.charCodeAt(i))|0; print(out.length, h, out.slice(-5).join(','));
    ,
        \\573 -467641817 RangeError,1,1,RangeError,62
        \\
    );
}

test "heap BigInt division and remainder by a short divisor use the one-limb kernel" {
    try helpers.expectPrints(
        \\var out=[]; var as=[2n**64n,2n**64n+5n,-(2n**64n)-5n,2n**200n+12345n,-(2n**200n)-12345n,(2n**63n)*3n,2n**4000n+1n, 18446744073709551617n];
        \\var bs=[1n,-1n,2n,-2n,3n,97n,-97n,1000000007n,2n**62n,-(2n**62n),2n**63n-1n,-(2n**63n)+1n];
        \\for (const a of as) for (const b of bs) { const q=a/b, r=a%b; out.push(String(q%1000000007n)+'/'+q.toString(16).length+'/'+String(r)); }
        \\function t(f){ try { out.push(String(f())); } catch(e){ out.push(e.constructor.name); } }
        \\t(()=>(2n**100n)/0n); t(()=>(2n**100n)%0n); t(()=>(2n**64n)/(2n**64n)); t(()=>typeof ((2n**64n+1n)/(2n**63n)));
        \\var h=0; for (const s of out) for (let i=0;i<s.length;i++) h=(h*31+s.charCodeAt(i))|0; print(out.length, h, out.slice(0,6).join(' '), out.slice(-4).join(','));
    ,
        \\100 1775761045 582344008/17/0 -582344008/18/0 291172004/16/0 -291172004/17/0 194114669/16/1 985384996/15/61 RangeError,RangeError,1,bigint
        \\
    );
}

test "a heap BigInt times a short one is one carry pass and one-limb operands still compact" {
    try helpers.expectPrints(
        \\var out=[]; var hs=[2n**64n,2n**64n+5n,-(2n**64n)-5n,2n**200n+12345n,-(2n**200n)-1n,3000000000n,-3000000000n,2n**63n,2n**128n-1n];
        \\var ss=[0n,1n,-1n,2n,-2n,37n,-97n,2n**31n,2n**62n,-(2n**62n),2n**63n-1n,-(2n**63n)];
        \\for (const h of hs) for (const s of ss) { const p=h*s, q=s*h; out.push(String(p%1000000007n)+'/'+p.toString(16).length+(p===q?'':'!')); }
        \\var u=1n, v=0n; for (let i=0;i<200;i++){ const t=u*37n - v; v=u; u=t % (2n**300n); } out.push(String(u%1000000007n));
        \\var h=0; for (const s of out) for (let i=0;i<s.length;i++) h=(h*31+s.charCodeAt(i))|0; print(out.length, h, out.slice(0,8).join(' '));
    ,
        \\109 1388994247 0/1 582344008/17 -582344008/18 164688009/17 -164688009/18 546728149/18 -487368384/19 936761609/24
        \\
    );
}

test "steady-state generator steps enter the resident shells directly and park in place" {
    try helpers.expectPrints(
        \\var out=[];
        \\function* r(n){ try { for (let i=0;i<n;i++) { const v = yield i; if (v === 'boom') throw new Error('B'+i); } } finally { out.push('f'+n); } }
        \\var s=0; for (const v of r(50)) s+=v; out.push(s);
        \\var it=r(10); it.next(); it.next(); it.next(); out.push(JSON.stringify(it.next())); try { it.next('boom'); } catch(e){ out.push(e.message); } out.push(JSON.stringify(it.next()));
        \\var a=r(5); a.next(); a.next(); out.push(JSON.stringify(a.return(7))); out.push(JSON.stringify(a.next()));
        \\var b=r(5); b.next(); b.next(); try { b.throw(new Error('T')); } catch(e){ out.push(e.message); }
        \\function* cap(){ let k=0; const get=()=>k; while (k<4) { k++; yield get; } }
        \\var fs=[]; for (const g of cap()) fs.push(g); out.push(fs.map(f=>f()).join(''));
        \\function* deep(){ for (let i=0;i<3;i++) { try { yield i; } catch (e) { out.push('c'+e); } } }
        \\var d=deep(); d.next(); out.push(JSON.stringify(d.throw('X'))); out.push(JSON.stringify(d.next())); out.push(JSON.stringify(d.next()));
        \\print(out.join(','));
    ,
        \\f50,1225,{"value":3,"done":false},f10,B3,{"done":true},f5,{"value":7,"done":true},{"done":true},f5,T,4444,cX,{"value":1,"done":false},{"value":2,"done":false},{"done":true}
        \\
    );
}

test "a pattern anchored by a non-multiline caret matches only at its start index" {
    try helpers.expectPrints(
        \\var out=[]; function p(v){ out.push(JSON.stringify(v)); }
        \\var s='abc\nabd\nxab';
        \\p(s.match(/^ab/)); p(s.match(/^x/)); p(s.match(/^ab/m)); p(s.match(/^x/m)); p(s.match(/^ab/g)); p(s.match(/^ab/gm)); p(s.match(/^(a)(b)?/));
        \\var g=/^ab/g; p(g.exec(s)); p(g.lastIndex); p(g.exec(s)); p(g.lastIndex);
        \\var y=/^ab/y; y.lastIndex=4; p(y.exec(s)); y.lastIndex=0; p(y.exec(s));
        \\p(/^a|b/.exec('xb')); p(/(^a)|b/.exec('xb')); p(/^(?:a|x)b/.exec(s)); p(/(?=^)a/.exec('ba')); p(/^$/.exec('')); p(/^/.exec('zz')); p(/^\b/.exec(' a'));
        \\p('a,b,c'.split(/^,/)); p('aaa'.replace(/^a/g,'X')); p([...'abab'.matchAll(/^ab/g)].map(m=>m.index));
        \\var big='x'.repeat(20000)+'#c'; p(big.match(/^#([^\n]*)/)); p(('#'+big).match(/^#(x*)/)[1].length);
        \\p(/^\d+/.exec('123abc')); p(/^\d+/.exec('abc123')); p(/^[a-z]+/i.exec('ABc1'));
        \\print(out.join(' '));
    ,
        \\["ab"] null ["ab"] ["x"] ["ab"] ["ab","ab"] ["ab","a","b"] ["ab"] 2 null 0 null ["ab"] ["b"] ["b",null] ["ab"] null [""] [""] null ["a,b,c"] "Xaa" [0] null 20000 ["123"] null ["ABc"]
        \\
    );
}

test "overlapping dense-array and typed-array moves keep their element order" {
    try helpers.expectPrints(
        \\var out=[]; function p(v){ out.push(JSON.stringify(v)); }
        \\var a=[0,1,2,3,4,5,6,7,8,9]; a.splice(3,0,'x','y'); p(a); a.splice(2,4); p(a); a.splice(0,1,'a','b','c'); p(a); a.splice(a.length-1,1); p(a);
        \\var b=[1,2,3]; b.unshift(9,8); p(b); b.shift(); p(b); var big=[]; for (let i=0;i<50;i++) big.splice(big.length>>1,0,i); p(big);
        \\var c=[1,2,3,4,5,6,7,8]; c.copyWithin(2,0,5); p(c); c.copyWithin(0,3); p(c);
        \\var t=new Uint8Array([1,2,3,4,5,6,7,8]); t.copyWithin(3,0,5); p(Array.from(t)); t.copyWithin(0,2); p(Array.from(t));
        \\var f=new Float64Array([1.5,2.5,3.5,4.5,5.5]); f.copyWithin(1,0,3); p(Array.from(f));
        \\var u=[]; for (let i=0;i<40;i++) u.unshift(i); p(u.slice(0,5)); p(u.slice(-5));
        \\var s=[]; for (let i=0;i<30;i++) s.push({i}); s.splice(10,5); p(s.map(o=>o.i).join(''));
        \\print(out.join(' '));
    ,
        \\[0,1,2,"x","y",3,4,5,6,7,8,9] [0,1,4,5,6,7,8,9] ["a","b","c",1,4,5,6,7,8,9] ["a","b","c",1,4,5,6,7,8] [9,8,1,2,3] [8,1,2,3] [1,3,5,7,9,11,13,15,17,19,21,23,25,27,29,31,33,35,37,39,41,43,45,47,49,48,46,44,42,40,38,36,34,32,30,28,26,24,22,20,18,16,14,12,10,8,6,4,2,0] [1,2,1,2,3,4,5,8] [2,3,4,5,8,4,5,8] [1,2,3,1,2,3,4,5] [3,1,2,3,4,5,4,5] [1.5,1.5,2.5,3.5,5.5] [39,38,37,36,35] [4,3,2,1,0] "0123456789151617181920212223242526272829"
        \\
    );
}

test "Map and Set integer-key hashing keeps SameValueZero across ints doubles and strides" {
    try helpers.expectPrints(
        \\var out=[]; function p(v){ out.push(JSON.stringify(v)); }
        \\var m=new Map(); m.set(1,'a'); p(m.get(1.0)); m.set(2.0,'b'); p(m.get(2)); m.set(-0,'z'); p(m.get(0)); p(m.has(+0)); m.set(NaN,'n'); p(m.get(NaN)); p(m.size);
        \\m.set(2147483647,'max'); p(m.get(2147483647.0)); m.set(2147483648,'big'); p(m.get(2**31)); m.set(-2147483648,'min'); p(m.get(-(2**31))); m.set(0.5,'h'); p(m.get(0.5)); p(m.get(1.5));
        \\var s=new Set([1,1.0,-0,0,NaN,NaN,3,'3',4294967296,1e300,-1,-1.0]); p([...s]);
        \\var st=new Map(); for (let i=-5000;i<5000;i++) st.set(i*1024, i); var c=0; for (let i=-5000;i<5000;i++) if (st.get(i*1024)===i) c++; p(c); p(st.has(1024.0)); p(st.has(1023));
        \\for (let i=0;i<5000;i++) st.delete(i*1024); p(st.size); var order=[]; st.forEach((v,k)=>{ if (order.length<5) order.push(k); }); p(order);
        \\var w=new Map(); for (let i=0;i<100;i++) w.set(i*0.25, i); p(w.get(24.75)); p(w.get(25)); p(w.size);
        \\print(out.join(' '));
    ,
        \\"a" "b" "z" true "n" 4 "max" "big" "min" "h"  [1,0,null,3,"3",4294967296,1e+300,-1] 10000 true false 5000 [-5120000,-5118976,-5117952,-5116928,-5115904] 99  100
        \\
    );
}

test "Array.from reserves large pristine Map Set and Array iterator results" {
    try helpers.expectPrints(
        \\var out=[]; var st=new Set(); for (let i=0;i<100000;i++) st.add(i*2); var a=Array.from(st); out.push(a.length, a[0], a[99999], a[50000]);
        \\var m=new Map(); for (let i=0;i<70000;i++) m.set('k'+i, i); var e=Array.from(m); out.push(e.length, e[69999][0], e[69999][1]);
        \\var big=[]; for (let i=0;i<80000;i++) big.push(i); var it=big.values(); it.next(); var b=Array.from(it); out.push(b.length, b[0], b[79998]);
        \\var c=Array.from(st, x=>x+1); out.push(c.length, c[99999]);
        \\print(out.join(','));
    ,
        \\100000,0,199998,100000,70000,k69999,69999,79999,1,79999,100000,199999
        \\
    );
}

test "TypedArray map stores Number results directly and converts everything else" {
    try helpers.expectPrints(
        \\var out=[]; function p(v){ out.push(JSON.stringify(v)); }
        \\p(Array.from(new Int8Array([1,2,3]).map(x=>x*100))); p(Array.from(new Uint8ClampedArray([1,2,3]).map(x=>x*200))); p(Array.from(new Float32Array([1,2]).map(x=>x/3)));
        \\p(Array.from(new Uint16Array([1,2]).map(x=>'7'))); p(Array.from(new Int32Array([1,2]).map(x=>({valueOf(){return 9}}))));
        \\p(Array.from(new BigInt64Array([1n,2n]).map(x=>x*3n)).map(String)); try { new BigInt64Array([1n]).map(x=>1); } catch(e){ p(e.constructor.name); }
        \\class Big extends Int16Array { static get [Symbol.species](){ return function(n){ return new Int16Array(n+2); }; } }
        \\p(Array.from(new Big([5,6]).map(x=>x+1)));
        \\var rab=new ArrayBuffer(8,{maxByteLength:16}); var ta=new Uint8Array(rab); for(let i=0;i<8;i++) ta[i]=i;
        \\try { p(Array.from(ta.map((x,i)=>{ if(i==2) rab.resize(4); return x+10; }))); } catch(e){ p(e.constructor.name); }
        \\p(Array.from(new Float64Array([1.5,NaN,-0]).map(x=>x)).map(String));
        \\print(out.join(' '));
    ,
        \\[100,-56,44] [200,255,255] [0.3333333432674408,0.6666666865348816] [7,7] [9,9] ["3","6"] "TypeError" [6,7,0,0] [10,11,12,13,0,0,0,0] ["1.5","NaN","0"]
        \\
    );
}

test "Array.from copies a pristine Number-kind typed array and keeps the protocol otherwise" {
    try helpers.expectPrints(
        \\var out=[]; function p(v){ out.push(JSON.stringify(v)); }
        \\p(Array.from(new Int8Array([1,-2,3]))); p(Array.from(new Uint8ClampedArray([300,-1]))); p(Array.from(new Float64Array([1.5,NaN,-0])).map(String)); p(Array.from(new Float32Array([0.1])));
        \\p(Array.from(new Uint32Array([4294967295]))); p(Array.from(new Int16Array(0))); p(Array.from(new Int32Array([5,6,7,8]).subarray(1,3)));
        \\var rab=new ArrayBuffer(4,{maxByteLength:8}); var tr=new Uint8Array(rab); tr.set([1,2,3,4]); rab.resize(6); p(Array.from(tr)); rab.resize(2); p(Array.from(tr));
        \\p(Array.from(new BigInt64Array([1n,2n])).map(String));
        \\var d=new Uint8Array(4); d.buffer.transfer(); try { p(Array.from(d)); } catch(e){ p(e.constructor.name); }
        \\var saved=Object.getPrototypeOf([][Symbol.iterator]()).next; var calls=0; Object.getPrototypeOf([][Symbol.iterator]()).next=function(){ calls++; return saved.call(this); };
        \\p(Array.from(new Uint8Array([9,8]))); p(calls); Object.getPrototypeOf([][Symbol.iterator]()).next=saved;
        \\p(Array.from(new Uint8Array([1,2]), x=>x*10)); var a=Array.from(new Uint16Array([7])); a.push(1); p(a);
        \\print(out.join(' '));
    ,
        \\[1,-2,3] [255,0] ["1.5","NaN","0"] [0.10000000149011612] [4294967295] [] [6,7] [1,2,3,4,0,0] [1,2] ["1","2"] "TypeError" [9,8] 6 [10,20] [7,1]
        \\
    );
}

test "regexp named groups build their object with plain data defines and keep duplicate-group order" {
    try helpers.expectPrints(
        \\var out=[]; function p(v){ out.push(JSON.stringify(v)); }
        \\var m=/(?<y>\d{4})-(?<m>\d{2})/.exec('x2024-05'); p(m.groups); p(Object.getPrototypeOf(m.groups)); p(Object.keys(m.groups));
        \\p(/(?<a>x)|(?<a>y)/.exec('y').groups); p(/(?<a>x)|(?<a>y)/.exec('x').groups); p(/(?<a>x)?(?<b>y)/.exec('y').groups);
        \\p(/(?<\u{1d4d1}>z)/u.exec('z').groups); p(/(?<abc>q)/.exec('q').groups); p(Object.getOwnPropertyDescriptor(/(?<k>.)/.exec('k').groups,'k'));
        \\var d=/(?<w>o)/d.exec('foo'); p(d.indices.groups); p('2024-05'.replace(/(?<y>\d+)-(?<m>\d+)/,'$<m>/$<y>')); p([...'a1b2'.matchAll(/(?<d>\d)/g)].map(x=>x.groups.d));
        \\print(out.join(' '));
    ,
        \\{"y":"2024","m":"05"} null ["y","m"] {"a":"y"} {"a":"x"} {"b":"y"} {"𝓑":"z"} {"abc":"q"} {"value":"k","writable":true,"enumerable":true,"configurable":true} {"w":[1,2]} "05/2024" ["1","2"]
        \\
    );
}

test "regexp first-character-set search finds every match the full scan finds" {
    try helpers.expectPrints(
        \\globalThis.print ??= (...a) => console.log(...a);
        \\var pats=[/[0-9]+/g,/foo|bar|baz/g,/\b(?:if|else|while|return)\b/g,/[a-z][0-9]/g,/x?y/g,/(a|b)c/g,/(?:ab|cd)+e/g,/[^a-z ]+/g,/\bw\w*/g,/[é-ö]+/g,/é|ab/g,/[A-Z]/g,/(\d)(\d)/g,/a(?=b)/g,/(?:x|)y/g,/\B[a-z]/g,/[0-9]+/gu,/é+/gu,/😀|a/gu,/[😀-😂]/gu,/[\s\S]x/g,/ab*c/g,/(?:a|b)?z/g,/[a-c]{2,}/g,/(?:foo)/g,/z/g,/\d|é/g,/[^\x00-\x7f]/g,/[à-ÿ]x/g,/q[u]/g];
        \\var more=[/[0-9]+/gi,/a.b/g,/(?<=\()\w+/g,/^ab/gm,/(a)\1/g,/a*/g,/$/g,/[a-z]*q/g];
        \\var inputs=['var x = foo(bar) + 12; if (a) else b; while(1) return q','abcde ab cd abcde cdabe','éabö ÖÉx àx ab','😀a😁b😂c 12','','xyz yy xy y','aaab abc bbc bc','AzB9Q quiz','  \n\t9a8b', 'ab'.repeat(200)+'9'];
        \\var out=[];
        \\for (const re of pats.concat(more)) for (const s of inputs) {
        \\  re.lastIndex=0; const ms=[]; let m, guard=0; while ((m=re.exec(s)) && guard++<500) { ms.push(m.index+':'+m[0]+':'+m.slice(1).join(',')); if (m[0]==='') re.lastIndex++; }
        \\  out.push(ms.join('|'));
        \\  out.push([...s.matchAll(re)].map(x=>x.index).join(','));
        \\}
        \\var h=0; for (const x of out) for (let i=0;i<x.length;i++) h=(h*31+x.charCodeAt(i))|0;
        \\print(out.length, h);
    ,
        \\760 -2069854986
        \\
    );
}

test "regexp first-character-set search covers case-folded atoms and their non-ASCII folds" {
    try helpers.expectPrints(
        \\globalThis.print ??= (...a) => console.log(...a);
        \\var pats=[/foo|bar/gi,/\b(?:if|else)\b/gi,/[a-c]+x/gi,/k/gi,/s/gi,/[k-m]/gi,/é/gi,/ſ|k/gi,/[ÿ]/gi,/µ/gi,/[0-9]+/g,/foo|bar|baz/g,/\b(?:if|else|while|return)\b/g,/[a-z][0-9]/g,/x?y/g,/(a|b)c/g,/(?:ab|cd)+e/g,/[^a-z ]+/g,/\bw\w*/g,/[é-ö]+/g,/é|ab/g,/[A-Z]/g,/(\d)(\d)/g,/a(?=b)/g,/(?:x|)y/g,/\B[a-z]/g,/[0-9]+/gu,/é+/gu,/😀|a/gu,/[😀-😂]/gu,/[\s\S]x/g,/ab*c/g,/(?:a|b)?z/g,/[a-c]{2,}/g,/(?:foo)/g,/z/g,/\d|é/g,/[^\x00-\x7f]/g,/[à-ÿ]x/g,/q[u]/g];
        \\var more=[/[0-9]+/gi,/a.b/g,/(?<=\()\w+/g,/^ab/gm,/(a)\1/g,/a*/g,/$/g,/[a-z]*q/g];
        \\var inputs=['IF If iF else ELSE \u212a k K \u017f s S ÿ Ÿ µ Μ FOO Bar','var x = foo(bar) + 12; if (a) else b; while(1) return q','abcde ab cd abcde cdabe','éabö ÖÉx àx ab','😀a😁b😂c 12','','xyz yy xy y','aaab abc bbc bc','AzB9Q quiz','  \n\t9a8b', 'ab'.repeat(200)+'9'];
        \\var out=[];
        \\for (const re of pats.concat(more)) for (const s of inputs) {
        \\  re.lastIndex=0; const ms=[]; let m, guard=0; while ((m=re.exec(s)) && guard++<500) { ms.push(m.index+':'+m[0]+':'+m.slice(1).join(',')); if (m[0]==='') re.lastIndex++; }
        \\  out.push(ms.join('|'));
        \\  out.push([...s.matchAll(re)].map(x=>x.index).join(','));
        \\}
        \\var h=0; for (const x of out) for (let i=0;i<x.length;i++) h=(h*31+x.charCodeAt(i))|0;
        \\print(out.length, h);
    ,
        \\1056 -743450787
        \\
    );
}

test "closure var-ref stores of young objects into promoted cells survive a minor" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const nursery_enabled = js.runtime.gc.nursery.enabled;
    defer js.runtime.gc.nursery.enabled = nursery_enabled;
    js.runtime.gc.nursery.enabled = true;
    _ = try js.eval(
        \\var make = function () {
        \\  var a = null, b = null;
        \\  let c = null;
        \\  return {
        \\    put(i) { a = { i }; },
        \\    set(i) { return (b = { i }).i; },
        \\    check(i) { c = { i }; },
        \\    read() { return [a.i, b.i, c.i].join(); },
        \\  };
        \\};
        \\globalThis.cells = make();
        \\cells.put(-1); cells.set(-1); cells.check(-1);
    );
    // Promote the closure cells, then store young objects into them.
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    for (0..3) |round| {
        var source: [96]u8 = undefined;
        const script = try std.fmt.bufPrint(&source, "cells.put({d}); cells.set({d}); cells.check({d});", .{ round, round, round });
        _ = try js.eval(script);
        _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
        var expected: [128]u8 = undefined;
        const want = try std.fmt.bufPrint(&expected, "if (cells.read() !== '{d},{d},{d}') throw new Error(cells.read());", .{ round, round, round });
        _ = try js.eval(want);
    }
}

test "put_field stores of young objects into a promoted receiver survive a minor" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const nursery_enabled = js.runtime.gc.nursery.enabled;
    defer js.runtime.gc.nursery.enabled = nursery_enabled;
    js.runtime.gc.nursery.enabled = true;
    _ = try js.eval(
        \\globalThis.holder = { x: null, y: null };
        \\globalThis.store = function (o, i) { o.x = { i }; o.y = { i }; };
        \\for (let i = 0; i < 4; i++) store(holder, -1);
    );
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    for (0..3) |round| {
        var source: [96]u8 = undefined;
        _ = try js.eval(try std.fmt.bufPrint(&source, "store(holder, {d});", .{round}));
        _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
        var expected: [128]u8 = undefined;
        _ = try js.eval(try std.fmt.bufPrint(&expected, "if (holder.x.i !== {d} || holder.y.i !== {d}) throw new Error('lost');", .{ round, round }));
    }
}

test "global var stores of young objects into promoted cells survive a minor" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const nursery_enabled = js.runtime.gc.nursery.enabled;
    defer js.runtime.gc.nursery.enabled = nursery_enabled;
    js.runtime.gc.nursery.enabled = true;
    _ = try js.eval(
        \\var gv = null;
        \\function storeGlobal(i) { gv = { i }; }
        \\storeGlobal(-1);
    );
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    for (0..3) |round| {
        var source: [96]u8 = undefined;
        _ = try js.eval(try std.fmt.bufPrint(&source, "storeGlobal({d});", .{round}));
        _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
        var expected: [96]u8 = undefined;
        _ = try js.eval(try std.fmt.bufPrint(&expected, "if (gv.i !== {d}) throw new Error('lost');", .{round}));
    }
}

test "radix formatting, apply-forwarding constructors and complex-parameter callbacks agree with QuickJS" {
    // Paths that test262 and the benchmarks leave unexecuted: non-decimal
    // Number.prototype.toString with a fraction, a constructor that forwards
    // `arguments` through `initialize.apply` (inlined once hot, then
    // invalidated by replacing the method), and array callbacks whose
    // parameter list needs the owned-argument call route.
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();
    try helpers.expectPrints(
        \\print([(0.1).toString(3),(1e21).toString(7),(1e-7).toString(36),(123.456).toString(2),(-0.5).toString(5),(2**53).toString(3),(1/3).toString(36),(255.5).toString(16)].join('|'));
        \\var Class = { create: function() { return function() { this.initialize.apply(this, arguments); } } };
        \\var V = Class.create(); V.prototype = { initialize: function(x, y, z) { this.x = x; this.y = y; this.z = z; } };
        \\function mk(i){ return new V(i, 2, 3); } var s = 0; for (var i = 0; i < 20000; i++) { var o = mk(i); s += o.x + o.y + o.z; } print(s);
        \\V.prototype.initialize = function(x){ this.x = -x; this.y = 0; this.z = 0; }; print(mk(5).x);
        \\var t=0; [1,2,3].map(function(a=1,...r){ t+=a+arguments.length+r.length; return a }); [3,1,2].sort(function(a,b=0){ t++; return a-b }); print(t);
    ,
        \\0.0022002200220022002200220022002201|5135235413265003023000000|0.000061oezo085tj|1111011.0111010010111100011010100111111011111001110111|-0.222222222222222222222222|1121202011211211122211100012101120|0.c|ff.8
        \\200090000
        \\-5
        \\24
        \\
    );
    _ = js;
}

test "mixed-width string equality, owned-argument Reflect.apply, huge exponents and fused-read TDZ agree with node" {
    // Paths no other test or benchmark executes: equality between strings
    // of different width or shape, Reflect.apply into a function whose
    // parameter list needs the owned-argument route, decimal exponents past
    // the fast parser, a branching constructor inlined at one hot site, a
    // builtin accessor read from one hot site, for-of over a capturing
    // next(), a fused closure-variable read in the temporal dead zone, and a
    // statement that fails after its return expression was re-attributed.
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();
    try helpers.expectPrints(
        \\var out = [];
        \\// equality between strings of different width or shape (rope vs flat)
        \\function seq(a, b) { return a === b; } function sne(a, b) { return a !== b; }
        \\function leq(a, b) { return a == b; } function lne(a, b) { return a != b; }
        \\var wide = "Āb", narrow = "ab", rope = "x".repeat(300) + "y".repeat(300), flat = ("x".repeat(300) + "y".repeat(300)).split("").join("");
        \\out.push(seq(wide, narrow), sne(wide, narrow), leq(wide, narrow), lne(wide, narrow));
        \\out.push(seq(rope, flat), sne(rope, flat), leq(rope, flat), lne(rope, flat), leq(rope, "z"), lne(rope + "!", flat));
        \\out.push(seq("aĀ".slice(0, 1), "a"), lne("Āā", "Āā"));
        \\// a call through Reflect.apply into a function with a default parameter that reads `arguments`
        \\function dflt(a = 0) { return arguments.length + a; }
        \\out.push(Reflect.apply(dflt, undefined, [1, 2]), Reflect.apply(dflt, null, []), [3].map(function (v) { return Reflect.apply(dflt, null, [v, v, v]); })[0]);
        \\// a decimal exponent beyond the fast parser
        \\out.push(Number("1e99999999999"), Number("-1e99999999999"), Number("1e-99999999999"), Number("123456789012345678e-99999999999"));
        \\// a constructor with a branch, called from one hot site
        \\function P(x) { this.v = x ? 1 : 2; }
        \\var sum = 0; for (var i = 0; i < 2000; i++) sum += new P(i & 1).v; out.push(sum);
        \\// accessor on a builtin prototype read from one hot site
        \\var re = /a/gi, src = ""; for (var j = 0; j < 2000; j++) src = re.source + re.flags; out.push(src);
        \\// for-of over an iterator whose next() captures a variable
        \\var it = { [Symbol.iterator]() { return this; }, i: 0, next() { let n = this.i++; const g = () => n; return { done: n > 2, value: g }; } };
        \\var got = []; for (const f of it) got.push(f()); out.push(got.join(""));
        \\// a fused closure-variable read that hits the temporal dead zone
        \\function tdz() { var a, b, c, d, e = 1; return lateLet + e; }
        \\var tdzResult; try { tdz(); tdzResult = "no throw"; } catch (err) { tdzResult = err.constructor.name; }
        \\let lateLet = 1; out.push(tdzResult, tdz());
        \\// a statement that fails after its return expression was re-attributed
        \\var syn; try { Function("return g() x"); syn = "no throw"; } catch (err) { syn = err.constructor.name; } out.push(syn);
        \\// an indirect-eval `var` over a global accessor that has no setter
        \\Object.defineProperty(globalThis, "accOnly", { get() { return 1; }, configurable: true }); (0, eval)("var accOnly = 2"); out.push(typeof accOnly, accOnly);
        \\print(JSON.stringify(out, function (k, v) { return typeof v === "number" && !isFinite(v) ? String(v) : v; }));
    ,
        \\[false,true,false,true,true,false,true,false,false,true,true,false,3,0,6,"Infinity","-Infinity",0,0,3000,"agi","012","ReferenceError",2,"SyntaxError","number",1]
        \\
    );
    _ = js;
}

test "typed array default sort orders every element kind like node" {
    // The storage is sorted as unsigned keys of the element width: signed
    // and float kinds are mapped to keys and back. Pins the extremes of each
    // kind, -0 before +0, every NaN last (including one with the sign bit
    // set), and a view built from an unaligned copy.
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();
    try helpers.expectPrints(
        \\function chk(T, vals) { var a = new T(vals); a.sort(); return Array.from(a, function (v) { return Object.is(v, -0) ? "-0" : String(v); }).join(","); }
        \\var out = [];
        \\out.push(chk(Int8Array, [5, -128, 127, 0, -1, 3, -128]), chk(Uint8Array, [5, 255, 0, 128, 127]), chk(Uint8ClampedArray, [300, -5, 7, 128]));
        \\out.push(chk(Int16Array, [5, -32768, 32767, 0, -1]), chk(Uint16Array, [5, 65535, 0, 32768]), chk(Int32Array, [5, -2147483648, 2147483647, 0, -1]), chk(Uint32Array, [5, 4294967295, 0, 2147483648]));
        \\var f = [3.5, -0, 0, NaN, -Infinity, Infinity, -1.5, 0, -0, NaN, 1e-40, -1e-40, 2];
        \\out.push(chk(Float16Array, f), chk(Float32Array, f), chk(Float64Array, f));
        \\out.push(chk(BigInt64Array, [5n, -9223372036854775808n, 9223372036854775807n, 0n, -1n]), chk(BigUint64Array, [5n, 18446744073709551615n, 0n, 9223372036854775808n]));
        \\// a negative NaN written through another view still sorts last
        \\var buf = new ArrayBuffer(32), dv = new DataView(buf); dv.setFloat64(0, 1, true); dv.setUint32(12, 0xfff80000, true); dv.setFloat64(16, -1, true); dv.setFloat64(24, -Infinity, true);
        \\out.push(chk(Float64Array, new Float64Array(buf)));
        \\// an unaligned view
        \\var u = new Uint8Array(41), odd = new DataView(u.buffer, 1, 40); for (var i = 0; i < 5; i++) odd.setFloat64(i * 8, [3, -2, NaN, -0, 0][i], true);
        \\var copy = new Float64Array(5); var bytes = new Uint8Array(u.buffer.slice(1, 41)); copy = new Float64Array(bytes.buffer); out.push(chk(Float64Array, copy));
        \\var big = new Int32Array(5000); for (var i = 0; i < 5000; i++) big[i] = (i * 7919) % 5003 - 2500; big.sort(); var ok = true; for (var i = 1; i < 5000; i++) if (big[i - 1] > big[i]) ok = false; out.push(ok);
        \\print(out.join("|"));
    ,
        \\-128,-128,-1,0,3,5,127|0,5,127,128,255|0,7,128,255|-32768,-1,0,5,32767|0,5,32768,65535|-2147483648,-1,0,5,2147483647|0,5,2147483648,4294967295|-Infinity,-1.5,-0,-0,-0,0,0,0,2,3.5,Infinity,NaN,NaN|-Infinity,-1.5,-9.99994610111476e-41,-0,-0,0,0,9.99994610111476e-41,2,3.5,Infinity,NaN,NaN|-Infinity,-1.5,-1e-40,-0,-0,0,0,1e-40,2,3.5,Infinity,NaN,NaN|-9223372036854775808,-1,0,5,9223372036854775807|0,5,9223372036854775808,18446744073709551615|-Infinity,-1,1,NaN|-2,-0,0,3,NaN|true
        \\
    );
    _ = js;
}

test "nested functions share their outermost function's source text" {
    var engine_instance = try helpers.TestEngine.init(std.testing.allocator);
    defer engine_instance.deinit();
    const js = &engine_instance;
    var output_buffer: [1024]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    _ = try js.evalWithOutput(
        \\function outer(x) { function inner(a) { return a + x; } var arrow = (b) => b * 2; class C { static s() {} m() { return () => 3; } } return [inner, arrow, C]; }
        \\var parts = outer(1);
        \\var deep = new parts[2]().m();
        \\print([outer.toString().length, parts[0], parts[1], parts[2], parts[2].s, parts[2].prototype.m, deep].map(String).join(" | "));
    , &output);
    try std.testing.expectEqualStrings(
        \\159 | function inner(a) { return a + x; } | (b) => b * 2 | class C { static s() {} m() { return () => 3; } } | s() {} | m() { return () => 3; } | () => 3
        \\
    , output.buffered());
    // One text for the nest: `outer` views all of it, every function inside
    // views a range of it and holds a reference.
    const outer = try common.globalFunctionBytecode(js, "outer");
    const outer_view = outer.sourceView().?;
    try std.testing.expect(outer_view.isWhole());
    try std.testing.expectEqual(@as(usize, 159), outer_view.len);
    // outer, inner, arrow, the class constructor, s, m and m's arrow.
    try std.testing.expectEqual(@as(u32, 7), outer_view.text.refs);
    var nested: usize = 0;
    for (outer.cpoolSlice()) |value| {
        const child = zjs.exec.call_runtime.functionBytecodeFromValue(value) orelse continue;
        const view = child.sourceView().?;
        try std.testing.expectEqual(outer_view.text, view.text);
        try std.testing.expect(!view.isWhole());
        try std.testing.expectEqual(@as(usize, 0), child.ownedSourceBytes());
        nested += 1;
    }
    try std.testing.expect(nested >= 3);
    try std.testing.expectEqual(outer_view.text.allocationBytes(), outer.ownedSourceBytes());

    // An inner function outlives the function it was nested in and still
    // reads its text: the text goes with its last view, not with its owner.
    _ = try js.eval(
        \\var survivor = (function wrapper() { var pad = "0123456789"; return function kept() { return pad; }; })();
    );
    // The exact refcount below depends on collecting the unreachable owner.
    // Only the survivor is rooted by JS after the invocation returns.
    _ = try js.runtime.collectForTest();
    output = std.Io.Writer.fixed(&output_buffer);
    _ = try js.evalWithOutput(
        \\print(String(survivor), survivor());
    , &output);
    try std.testing.expectEqualStrings(
        \\function kept() { return pad; } 0123456789
        \\
    , output.buffered());
    const kept = try common.globalFunctionBytecode(js, "survivor");
    try std.testing.expect(!kept.sourceView().?.isWhole());
    try std.testing.expectEqual(@as(u32, 1), kept.sourceView().?.text.refs);

    // Functions at the top level of a unit are each their own nest.
    _ = try js.eval(
        \\function first() {}
        \\function second() {}
    );
    const first = try common.globalFunctionBytecode(js, "first");
    const second = try common.globalFunctionBytecode(js, "second");
    try std.testing.expect(first.sourceView().?.text != second.sourceView().?.text);
    try std.testing.expect(first.sourceView().?.isWhole() and second.sourceView().?.isWhole());
}

test "an accessor slot points at an immutable getter/setter pair" {
    var engine_instance = try helpers.TestEngine.init(std.testing.allocator);
    defer engine_instance.deinit();
    const js = &engine_instance;
    const rt = js.runtime;
    _ = try js.eval(
        \\var calls = 0;
        \\var holder = {};
        \\Object.defineProperty(holder, "x", { get: function () { calls++; return 7; }, configurable: true });
    );
    const global = try zjs.exec.zjs_vm.contextGlobal(js.context);
    const holder = try core.Object.expect(try global.getProperty(try rt.internAtom("holder")));
    const index = holder.findProperty(try rt.internAtom("x")).?;
    const first = holder.propertyEntry(index).slot.accessor;
    try std.testing.expect(first.getter != null and first.setter == null);
    try std.testing.expectEqual(core.gc.GcKind.property_storage, core.Object.accessorPairHeader(first).metaConst().flags.kind);

    // Redefining mints a new pair and leaves the old one as it was: a slot
    // copy may be sharing it.
    _ = try js.eval(
        \\Object.defineProperty(holder, "x", { set: function (v) { calls += v; } });
    );
    const second = holder.propertyEntry(index).slot.accessor;
    try std.testing.expect(second != first);
    try std.testing.expectEqual(first.getter, second.getter);
    try std.testing.expect(second.setter != null and first.setter == null);

    // The pair is a storage cell only its owner's trace marks. A long-lived
    // owner that takes a fresh pair must keep it across collections that do
    // not retrace the owner, and across a whole-heap one.
    _ = try rt.collectFull();
    _ = try js.eval(
        \\Object.defineProperty(holder, "y", { get: function () { return 11; } });
        \\var churn = [];
        \\for (var i = 0; i < 200000; i++) churn = [{ i: i }, churn.length];
        \\holder.x = 5;
        \\assert.sameValue(holder.x, 7);
        \\assert.sameValue(holder.y, 11);
        \\assert.sameValue(calls, 6);
    );
    _ = try rt.collectFull();
    _ = try js.eval(
        \\assert.sameValue(holder.y, 11);
        \\assert.sameValue(Object.getOwnPropertyDescriptor(holder, "x").set.length, 1);
        \\// Strict arguments: `callee` is an accessor pair of its own.
        \\(function () { "use strict"; var a = arguments; churn = null; assert.throws(TypeError, function () { return a.callee; }); })(1, 2);
    );
}

test "object literals and small constructors keep up to eight properties in their own cell" {
    var engine_instance = try helpers.TestEngine.init(std.testing.allocator);
    defer engine_instance.deinit();
    const js = &engine_instance;
    const rt = js.runtime;
    _ = try js.eval(
        \\var three = { a: 1, b: 2, c: 3 };
        \\var four = { a: 1, b: 2, c: 3, d: 4 };
        \\var five = { a: 1, b: 2, c: 3, d: 4, e: 5 };
        \\var eight = { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8 };
        \\var nine = { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8, i: 9 };
        \\function Six() { this.a = 1; this.b = 2; this.c = 3; this.d = 4; this.e = 5; this.f = 6; }
        \\for (var i = 0; i < 8; i++) var six = new Six();
        \\assert.sameValue(three.a + four.d + five.e + eight.h + nine.i + six.f, 1 + 4 + 5 + 8 + 9 + 6);
    );
    const global = try zjs.exec.zjs_vm.contextGlobal(js.context);
    const Expectation = struct { name: []const u8, capacity: ?usize };
    for ([_]Expectation{
        .{ .name = "three", .capacity = core.Object.inline_capacity_narrow },
        .{ .name = "four", .capacity = core.Object.inline_capacity_narrow },
        .{ .name = "five", .capacity = core.Object.inline_capacity_wide },
        .{ .name = "eight", .capacity = core.Object.inline_capacity_wide },
        .{ .name = "nine", .capacity = null },
        .{ .name = "six", .capacity = core.Object.inline_capacity_wide },
    }) |expected| {
        const object = try core.Object.expect(try global.getProperty(try rt.internAtom(expected.name)));
        if (expected.capacity) |capacity| {
            try std.testing.expect(object.propertyStorageIsInline());
            try std.testing.expectEqual(capacity, object.inlineCapacity());
        } else {
            try std.testing.expect(!object.propertyStorageIsInline());
        }
    }
}

test "an object created without a capacity takes the default root, whatever was reserved under its prototype" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const prototype = try core.Object.createPlainObject(rt, null);
    // A 64-slot root under this prototype now exists in the shape table.
    const reserved = try core.Object.createWithOwnPropertyCapacity(rt, core.class.ids.object, prototype, 64);
    try std.testing.expectEqual(@as(u32, 64), reserved.shape_ref.prop_size);
    const plain = try core.Object.create(rt, core.class.ids.object, prototype);
    try std.testing.expectEqual(@as(u32, core.shape.initial_prop_size), plain.shape_ref.prop_size);
    try plain.defineOwnProperty(rt, try rt.internAtom("value"), core.Descriptor.data(core.JSValue.int32(1), .all));
    try std.testing.expectEqual(@as(u32, core.shape.initial_prop_size), plain.shape_ref.prop_size);
}

test "dead ArrayBuffers on a small heap are freed after two megabytes of them" {
    var engine_instance = try helpers.TestEngine.init(std.testing.allocator);
    defer engine_instance.deinit();
    const js = &engine_instance;
    const rt = js.runtime;
    const majors_before = rt.gc.stats.cycle_gc_count;
    // 64 one-megabyte buffers, each dead when the next is made. Their bytes
    // are off the heap account, so only the external debt can ask for the
    // major that frees them.
    _ = try js.eval(
        \\var sum = 0;
        \\for (var i = 0; i < 64; i++) {
        \\    var bytes = new Uint8Array(1 << 20);
        \\    bytes[i] = i;
        \\    sum += bytes[i];
        \\}
        \\assert.sameValue(sum, 2016);
    );
    try std.testing.expect(rt.gc.stats.cycle_gc_count - majors_before >= 16);
    // Six megabytes at the high-water mark: the debt is posted two buffers
    // in and served at the next allocation boundary, and a buffer that was
    // alive at one major is only found dead by the next. The 64 MB debt
    // floor let ten accumulate.
    try std.testing.expect(rt.gc.stats.peak_external_bytes <= 7 * 1024 * 1024);
}

/// Live bytes and their high-water mark over a child allocator.
const PeakAllocator = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grew(self: *PeakAllocator, old_len: usize, new_len: usize) void {
        self.live = self.live - old_len + new_len;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grew(0, len);
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.grew(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.grew(memory.len, new_len);
        return moved;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.live -= memory.len;
    }
};

test "compiling case-insensitive regexp literals leaves no working sets in the compile arena" {
    var counting: PeakAllocator = .{ .child = std.testing.allocator };
    var engine_instance = try helpers.TestEngine.init(counting.allocator());
    defer engine_instance.deinit();
    const js = &engine_instance;

    // 400 literals in a function that is compiled and never called. Each
    // case-insensitive class canonicalization builds about 20 KB of range
    // sets and frees them; an arena that cannot take them back held 8 MB of
    // them for this script.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "function unused(s) { return [\n");
    for (0..400) |i| try source.print(std.testing.allocator, "/[a-z]+{d}[^k-p]/i,\n", .{i});
    try source.appendSlice(std.testing.allocator, "].length; }\n");

    const before = counting.live;
    counting.peak = before;
    _ = try js.eval(source.items);
    try std.testing.expect(counting.peak - before < 2 * 1024 * 1024);
}

test "one-shot compilation releases function compilation buffers individually" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "function outer() {\n");
    for (0..36) |i| try source.print(std.testing.allocator, "function f{d}(x) {{ return x + {d}; }}\n", .{ i, i });
    try source.appendSlice(std.testing.allocator, "} 42;");

    var peaks: [2]usize = undefined;
    for (&peaks, 0..) |*peak, i| {
        var counting: PeakAllocator = .{ .child = std.testing.allocator };
        var js = try helpers.TestEngine.init(counting.allocator());
        defer js.deinit();
        try js.ensureTest262GlobalsInstalled();
        if (i == 1) _ = try js.eval("0");
        const before = counting.live;
        counting.peak = before;
        const result = try js.evalWithOptions(source.items, .{ .filename = "<repl>" });
        try std.testing.expectEqual(@as(i32, 42), result.as(.int));
        peak.* = counting.peak - before;
    }
    try std.testing.expect(peaks[0] < peaks[1]);
}

test "a program that keeps compiling keeps its compile arena until it stops" {
    var engine_instance = try helpers.TestEngine.init(std.testing.allocator);
    defer engine_instance.deinit();
    const js = &engine_instance;
    const rt = js.runtime;
    const idle_bytes = core.execution.idle_compile_arena_bytes;
    // One-shot scripts release their compilation storage. Subsequent
    // compilations retain a small chunk for reuse.
    _ = try js.eval("1 + 2");
    try std.testing.expectEqual(@as(usize, 0), rt.execution.spare_compile_arena.?.capacityBytes());
    _ = try js.eval("3 + 4");
    try std.testing.expect(rt.execution.spare_compile_arena.?.capacityBytes() > 0);
    try std.testing.expect(rt.execution.spare_compile_arena.?.capacityBytes() <= 8 * 1024);

    // Enough functions that the arena outgrows what every compilation keeps,
    // inside one that is never called: evaluating the script allocates one
    // closure, so no collection runs before the test asks for one.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "function unused() {\n");
    for (0..400) |i| try source.print(std.testing.allocator, "function f{d}(a, b) {{ return a + b + {d}; }}\n", .{ i, i });
    try source.appendSlice(std.testing.allocator, "}\n");
    rt.setGCThreshold(std.math.maxInt(usize) / 2);

    // The scripts of a start-up are not a compiling loop: the first large
    // compilations leave nothing more behind than a small one does.
    for (1..core.execution.compile_run_min) |_| {
        _ = try js.eval(source.items);
        try std.testing.expect(rt.execution.spare_compile_arena.?.capacityBytes() <= idle_bytes);
    }
    // A sustained run keeps a large chunk and settles at a stable retained
    // capacity for successive compilations of the same source.
    _ = try js.eval(source.items);
    try std.testing.expect(rt.execution.spare_compile_arena.?.capacityBytes() > idle_bytes);
    _ = try js.eval(source.items);
    const kept = rt.execution.spare_compile_arena.?.capacityBytes();
    _ = try js.eval(source.items);
    try std.testing.expectEqual(kept, rt.execution.spare_compile_arena.?.capacityBytes());

    // One collection after a compilation only notes that the arena is idle;
    // a compilation before the next one keeps it.
    _ = try rt.collectForTest();
    try std.testing.expectEqual(kept, rt.execution.spare_compile_arena.?.capacityBytes());
    _ = try js.eval("1 + 1");
    _ = try rt.collectForTest();
    try std.testing.expectEqual(kept, rt.execution.spare_compile_arena.?.capacityBytes());

    // Two collections with nothing compiled between them: it is cut back.
    _ = try rt.collectForTest();
    try std.testing.expect(rt.execution.spare_compile_arena.?.capacityBytes() <= idle_bytes);
}
