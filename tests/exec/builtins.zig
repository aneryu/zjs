//! Exec integration tests: builtins.
const std = @import("std");
const zjs = @import("zjs");
const engine = zjs;
const core = zjs.core;
const helpers = @import("../harness.zig");
const op = zjs.bytecode.opcode.op;
const common = @import("common.zig");
const makeFixture = common.makeFixture;
const runFixture = common.runFixture;
const expectRejectedPromiseNamedError = common.expectRejectedPromiseNamedError;
const testNativeCallback = common.testNativeCallback;

// --- builtins ---

const objectFromValue = helpers.objectFromValue;

test "bare Math scalar fallback shares qjs edge semantics" {
    const math = engine.exec.math_ops;

    const rounded = try math.call(4, &.{core.JSValue.float64(-0.1)});
    try std.testing.expect(std.math.isNegativeZero(rounded));

    const powered = try math.call(6, &.{
        core.JSValue.int32(-1),
        core.JSValue.float64(std.math.inf(f64)),
    });
    try std.testing.expect(std.math.isNan(powered));

    const minimum = try math.call(7, &.{
        core.JSValue.int32(0),
        core.JSValue.float64(-0.0),
    });
    const maximum = try math.call(8, &.{
        core.JSValue.float64(-0.0),
        core.JSValue.int32(0),
    });
    try std.testing.expect(std.math.isNegativeZero(minimum));
    try std.testing.expect(!std.math.isNegativeZero(maximum));
    try std.testing.expectError(error.TypeError, math.call(9, &.{}));
}

test "Math min max induction range fast path preserves observable method lookup" {
    try helpers.expectPrints(
        \\let minSum = 0;
        \\for (let i = 0; i < 1000; i++) minSum += Math.min(i, 50);
        \\print(minSum);
        \\let maxSum = 0;
        \\for (let i = -3; i < 1000; i++) maxSum += Math.max(i, 4);
        \\print(maxSum);
        \\let reversed = 0;
        \\for (let i = -5; i < 5; i++) reversed += Math.min(2, i);
        \\print(reversed);
        \\let savedMin = Math.min;
        \\let calls = 0;
        \\Math.min = function(a, b) { calls++; return b - a; };
        \\let slow = 0;
        \\for (let i = 0; i < 1000; i++) slow += Math.min(i, 3);
        \\Math.min = savedMin;
        \\print(calls, slow);
    , "48725\n499522\n-8\n1000 -496500\n");
}

test "induction int32 sum range fast path preserves safe number results" {
    try helpers.expectPrints(
        \\let sum = 0;
        \\for (let i = 0; i < 60000; i++) sum += i;
        \\print(sum);
        \\let large = 0;
        \\for (let i = 0; i < 1000000; i++) large += i;
        \\print(large, typeof large);
        \\let offset = 10;
        \\for (let i = -3; i < 4; i++) offset += i;
        \\print(offset);
    , "1799970000\n499999500000 number\n10\n");
}

test "latin1 string literal append range fast path preserves fallbacks" {
    try helpers.expectPrints(
        \\let s = "a";
        \\for (let i = 0; i < 5; i++) s += "xy";
        \\print(s);
        \\let skipped = "z";
        \\for (let i = 3; i < 1; i++) skipped += "x";
        \\print(skipped);
        \\let calls = 0;
        \\let dynamic = { toString: function() { calls++; return "q"; } };
        \\for (let i = 0; i < 4; i++) dynamic += "x";
        \\print(calls, dynamic);
        \\let wide = "";
        \\for (let i = 0; i < 3; i++) wide += "é";
        \\print(wide.length, wide.charCodeAt(0), wide.charCodeAt(1), wide.charCodeAt(2));
    , "axyxyxyxyxy\nz\n1 qxxxx\n3 233 233 233\n");
}

test "latin1 string literal append range fast path collapses loop opcodes" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var profile = core.OpcodeProfile{};
    js.runtime.opcode_profile = &profile;
    defer js.runtime.opcode_profile = null;

    var output_buffer: [32]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOutput(
        \\let s = "";
        \\for (let i = 0; i < 2000; i++) s += "x";
        \\print(s.length);
    , &stream);

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings("2000\n", stream.buffered());
    try std.testing.expectEqual(@as(u64, 0), profile.count[op.add]);
}

test "latin1 string literal append range fast path accepts i8 loop limits" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var profile = core.OpcodeProfile{};
    js.runtime.opcode_profile = &profile;
    defer js.runtime.opcode_profile = null;

    var output_buffer: [32]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOutput(
        \\let s = "";
        \\for (let i = 0; i < 50; i++) s += "x";
        \\print(s.length);
    , &stream);

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings("50\n", stream.buffered());
    try std.testing.expectEqual(@as(u64, 0), profile.count[op.add]);
}

test "host output Number static literal fast path materializes lazy constructor" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var profile = core.OpcodeProfile{};
    js.runtime.opcode_profile = &profile;
    defer js.runtime.opcode_profile = null;

    var output_buffer: [32]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOutput(
        \\print(Number.parseInt("12345", 10));
    , &stream);

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings("12345\n", stream.buffered());
    try std.testing.expectEqual(@as(u64, 0), profile.count[op.get_field2]);
    try std.testing.expectEqual(@as(u64, 0), profile.count[op.call1]);
}

test "empty script eval uses root entry without user call opcodes" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var profile = core.OpcodeProfile{};
    js.runtime.opcode_profile = &profile;
    defer js.runtime.opcode_profile = null;

    const result = try js.eval("");

    try std.testing.expect(result.is(.undefined_value));
    // The root evaluator is not a bytecode `call` instruction, so entering its
    // generic VM path does not increment the user-call profile counters.
    try std.testing.expectEqual(@as(u64, 0), profile.totalOpcodeCount());
    try std.testing.expectEqual(@as(u64, 0), profile.call_frame_count);
}

test "short BigInt induction sum range fast path preserves exact results" {
    try helpers.expectPrints(
        \\let x = 0n;
        \\for (let i = 0n; i < 10000n; i++) x += i;
        \\print(x, typeof x);
        \\let y = 10n;
        \\for (let i = -3n; i < 4n; i++) y += i;
        \\print(y);
        \\let large = 9223372036854775806n;
        \\for (let i = 0n; i < 3n; i++) large += i;
        \\print(large);
        \\let skipped = 7n;
        \\for (let i = 5n; i < 3n; i++) skipped += i;
        \\print(skipped);
    , "49995000n bigint\n10n\n9223372036854775809n\n7n\n");
}

test "simple numeric bytecode call range fast path preserves side effect fallback" {
    try helpers.expectPrints(
        \\function add(a, b) { return a + b; }
        \\let direct = 0;
        \\for (let i = 0; i < 1000; i++) direct += add(i, 1);
        \\print(direct);
        \\function make(x) { return function(y) { return x + y; }; }
        \\const closure = make(1);
        \\let closed = 0;
        \\for (let i = 0; i < 1000; i++) closed += closure(i);
        \\print(closed);
        \\let calls = 0;
        \\function observed(a, b) { calls++; return a + b; }
        \\let slow = 0;
        \\for (let i = 0; i < 1000; i++) slow += observed(i, 1);
        \\print(calls, slow);
        \\function aliasCase() {
        \\  let captured = 1;
        \\  const reader = function(y) { return captured + y; };
        \\  for (let i = 0; i < 5; i++) captured += reader(i);
        \\  return captured;
        \\}
        \\print(aliasCase());
    , "500500\n500500\n1000 500500\n58\n");
}

test "invariant int32 property and dense array range fast path preserves observable reads" {
    try helpers.expectPrintsFresh(
        \\let own = { a: 1, b: 2 };
        \\let ownSum = 0;
        \\for (let i = 0; i < 1000; i++) ownSum += own.a;
        \\print(ownSum);
        \\let proto = { a: 7 };
        \\let child = Object.create(proto);
        \\let protoSum = 0;
        \\for (let i = 0; i < 1000; i++) protoSum += child.a;
        \\print(protoSum);
        \\let tab = [3];
        \\let arraySum = 0;
        \\for (let i = 0; i < 1000; i++) arraySum += tab[0];
        \\print(arraySum);
        \\let calls = 0;
        \\let guarded = {};
        \\Object.defineProperty(guarded, "a", { get: function() { calls++; return 2; } });
        \\let guardedSum = 0;
        \\for (let i = 0; i < 1000; i++) guardedSum += guarded.a;
        \\print(calls, guardedSum);
        \\let arrayCalls = 0;
        \\Object.defineProperty(Array.prototype, "0", { get: function() { arrayCalls++; return 4; }, configurable: true });
        \\let hole = [];
        \\let holeSum = 0;
        \\for (let i = 0; i < 1000; i++) holeSum += hole[0];
        \\delete Array.prototype[0];
        \\print(arrayCalls, holeSum);
    , "1000\n7000\n3000\n1000 2000\n1000 4000\n");
}

test "dense array modulo field range fast path preserves observable reads" {
    try helpers.expectPrints(
        \\const a = { x: 1, y: 0 };
        \\const b = { y: 0, x: 2 };
        \\const c = { z: 0, x: 3 };
        \\const arr = [a, b, c];
        \\let s = 0;
        \\for (let i = 0; i < 1000; i++) s += arr[i % 3].x;
        \\print(s);
        \\let calls = 0;
        \\const guarded = {};
        \\Object.defineProperty(guarded, "x", { get: function() { calls++; return 5; } });
        \\const observed = [{ x: 1 }, guarded, { x: 3 }];
        \\let observedSum = 0;
        \\for (let i = 0; i < 9; i++) observedSum += observed[i % 3].x;
        \\print(calls, observedSum);
        \\const signed = [{ x: 1 }, { x: -2 }, { x: 3 }];
        \\let signedSum = 0;
        \\for (let i = 0; i < 6; i++) signedSum += signed[i % 3].x;
        \\print(signedSum);
    , "1999\n3 27\n4\n");
}

test "dense array length indexed sum range fast path preserves observable reads" {
    try helpers.expectPrintsFresh(
        \\const direct = [];
        \\for (let i = 0; i < 1000; i++) direct[i] = i;
        \\let directSum = 0;
        \\for (let i = 0; i < direct.length; i++) directSum += direct[i];
        \\print(directSum);
        \\const signed = [-2, 3, -4];
        \\let signedSum = 0;
        \\for (let i = 0; i < signed.length; i++) signedSum += signed[i];
        \\print(signedSum);
        \\let calls = 0;
        \\Object.defineProperty(Array.prototype, "0", { get: function() { calls++; return 5; }, configurable: true });
        \\const hole = [, 2];
        \\let holeSum = 0;
        \\for (let i = 0; i < hole.length; i++) holeSum += hole[i];
        \\delete Array.prototype[0];
        \\print(calls, holeSum);
    , "499500\n-3\n1 7\n");
}

test "array named property simple set cache observes prototype changes" {
    try helpers.expectPrintsFresh(
        \\let first = [1];
        \\first.a = 1;
        \\print(first.a);
        \\let setterCount = 0;
        \\Object.defineProperty(Array.prototype, "a", {
        \\  set: function(v) { setterCount = v; },
        \\  configurable: true
        \\});
        \\let second = [2];
        \\second.a = 7;
        \\print(second.a);
        \\print(setterCount);
        \\delete Array.prototype.a;
        \\let third = [3];
        \\third.a = 9;
        \\print(third.a);
    , "1\nundefined\n7\n9\n");
}

test "Array.prototype.push fast path observes inherited indexed setter" {
    try helpers.expectPrintsFresh(
        \\let seen = 0;
        \\Object.defineProperty(Array.prototype, "2", {
        \\  set: function(v) { seen = v; },
        \\  configurable: true
        \\});
        \\let array = [1, 2];
        \\let result = array.push(3);
        \\print(seen);
        \\print(result);
        \\print(array.length);
        \\print(array[2]);
        \\print(Object.prototype.hasOwnProperty.call(array, "2"));
        \\delete Array.prototype[2];
    , "3\n3\n3\nundefined\nfalse\n");
}

test "array dense writers distinguish own Set holes and CreateDataProperty" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\(function () {
        \\    function hasOwn(object, key) {
        \\        return Object.prototype.hasOwnProperty.call(object, key);
        \\    }
        \\    var payload = { marker: "payload" };
        \\    var owners = [Array.prototype, Object.prototype];
        \\    for (var ownerIndex = 0; ownerIndex < owners.length; ownerIndex++) {
        \\        var owner = owners[ownerIndex];
        \\        var seen;
        \\        Object.defineProperty(owner, "1", {
        \\            set: function (value) { seen = value; },
        \\            configurable: true
        \\        });
        \\        try {
        \\            var existing = [0, 1];
        \\            existing[1] = payload;
        \\            assert.sameValue(seen, undefined);
        \\            assert.sameValue(existing[1], payload);
        \\            assert.sameValue(hasOwn(existing, "1"), true);
        \\            var hole = new Array(2);
        \\            hole[1] = payload;
        \\            assert.sameValue(seen, payload);
        \\            assert.sameValue(hasOwn(hole, "1"), false);
        \\            assert.sameValue(hole.length, 2);
        \\            seen = undefined;
        \\            var defined = new Array(2);
        \\            Object.defineProperty(defined, "1", {
        \\                value: payload,
        \\                writable: true,
        \\                enumerable: true,
        \\                configurable: true
        \\            });
        \\            assert.sameValue(seen, undefined);
        \\            assert.sameValue(defined[1], payload);
        \\            assert.sameValue(hasOwn(defined, "1"), true);
        \\
        \\            var literal = [0, payload];
        \\            var constructed = new Array(0, payload);
        \\            var fromResult = Array.from([0, payload]);
        \\            var ofResult = Array.of(0, payload);
        \\            var mapped = [0, 1].map(function () { return payload; });
        \\            var created = [literal, constructed, fromResult, ofResult, mapped];
        \\            for (var createdIndex = 0; createdIndex < created.length; createdIndex++) {
        \\                assert.sameValue(created[createdIndex][1], payload);
        \\                assert.sameValue(hasOwn(created[createdIndex], "1"), true);
        \\            }
        \\            assert.sameValue(seen, undefined);
        \\        } finally {
        \\            delete owner[1];
        \\        }
        \\    }
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "push splice fill and unshift preserve prototype and payload semantics" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\(function () {
        \\    function hasOwn(object, key) {
        \\        return Object.prototype.hasOwnProperty.call(object, key);
        \\    }
        \\    function run(owner, payload) {
        \\        var seen;
        \\        Object.defineProperty(owner, "1", {
        \\            set: function (value) { seen = value; },
        \\            configurable: true
        \\        });
        \\        try {
        \\            var pushed = [10];
        \\            assert.sameValue(pushed.push(payload), 2);
        \\            assert.sameValue(seen, payload);
        \\            assert.sameValue(hasOwn(pushed, "1"), false);
        \\            assert.sameValue(pushed.length, 2);
        \\
        \\            seen = undefined;
        \\            var spliced = [10];
        \\            var removed = spliced.splice(1, 0, payload);
        \\            assert.sameValue(removed.length, 0);
        \\            assert.sameValue(seen, payload);
        \\            assert.sameValue(hasOwn(spliced, "1"), false);
        \\            assert.sameValue(spliced.length, 2);
        \\
        \\            seen = undefined;
        \\            var filled = new Array(2);
        \\            filled[0] = 10;
        \\            assert.sameValue(filled.fill(payload, 1, 2), filled);
        \\            assert.sameValue(seen, payload);
        \\            assert.sameValue(hasOwn(filled, "1"), false);
        \\            assert.sameValue(filled.length, 2);
        \\
        \\            seen = undefined;
        \\            var unshifted = [10];
        \\            assert.sameValue(unshifted.unshift(payload), 2);
        \\            assert.sameValue(seen, 10);
        \\            assert.sameValue(unshifted[0], payload);
        \\            assert.sameValue(hasOwn(unshifted, "1"), false);
        \\            assert.sameValue(unshifted.length, 2);
        \\        } finally {
        \\            delete owner[1];
        \\        }
        \\    }
        \\
        \\    var owners = [Array.prototype, Object.prototype];
        \\    var payloads = [{ marker: "object" }, Symbol("symbol payload")];
        \\    for (var ownerIndex = 0; ownerIndex < owners.length; ownerIndex++) {
        \\        for (var payloadIndex = 0; payloadIndex < payloads.length; payloadIndex++) {
        \\            run(owners[ownerIndex], payloads[payloadIndex]);
        \\        }
        \\    }
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "array indexed setter guards follow the receiver realm" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\(function () {
        \\    function hasOwn(object, key) {
        \\        return Object.prototype.hasOwnProperty.call(object, key);
        \\    }
        \\    var other = $262.createRealm().global;
        \\    var payload = { marker: "cross-realm" };
        \\    var localSeen;
        \\    Object.defineProperty(Array.prototype, "1", {
        \\        set: function (value) { localSeen = value; },
        \\        configurable: true
        \\    });
        \\    try {
        \\        var foreignClean = other.eval("[10]");
        \\        assert.sameValue(other.Array.prototype.push.call(foreignClean, payload), 2);
        \\        assert.sameValue(localSeen, undefined);
        \\        assert.sameValue(foreignClean[1], payload);
        \\        assert.sameValue(hasOwn(foreignClean, "1"), true);
        \\
        \\        var localPolluted = [10];
        \\        assert.sameValue(other.Array.prototype.push.call(localPolluted, payload), 2);
        \\        assert.sameValue(localSeen, payload);
        \\        assert.sameValue(hasOwn(localPolluted, "1"), false);
        \\    } finally {
        \\        delete Array.prototype[1];
        \\    }
        \\
        \\    var foreignSeen;
        \\    other.Object.defineProperty(other.Object.prototype, "1", {
        \\        set: function (value) { foreignSeen = value; },
        \\        configurable: true
        \\    });
        \\    try {
        \\        var localClean = [10];
        \\        assert.sameValue(Array.prototype.push.call(localClean, payload), 2);
        \\        assert.sameValue(foreignSeen, undefined);
        \\        assert.sameValue(localClean[1], payload);
        \\        assert.sameValue(hasOwn(localClean, "1"), true);
        \\
        \\        var foreignPolluted = other.eval("[10]");
        \\        assert.sameValue(Array.prototype.push.call(foreignPolluted, payload), 2);
        \\        assert.sameValue(foreignSeen, payload);
        \\        assert.sameValue(hasOwn(foreignPolluted, "1"), false);
        \\    } finally {
        \\        delete other.Object.prototype[1];
        \\    }
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "array dense append guard distinguishes custom proxy and null prototypes" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function () {
        \\    function hasOwn(object, key) {
        \\        return Object.prototype.hasOwnProperty.call(object, key);
        \\    }
        \\    var customPayload = { marker: "custom" };
        \\    var customSeen;
        \\    var customPrototype = Object.create(Array.prototype);
        \\    Object.defineProperty(customPrototype, "1", {
        \\        set: function (value) { customSeen = value; },
        \\        configurable: true
        \\    });
        \\    var customArray = [10];
        \\    Object.setPrototypeOf(customArray, customPrototype);
        \\    assert.sameValue(Array.prototype.push.call(customArray, customPayload), 2);
        \\    assert.sameValue(customSeen, customPayload);
        \\    assert.sameValue(hasOwn(customArray, "1"), false);
        \\    var proxyPayload = Symbol("proxy payload");
        \\    var proxyKeys = [];
        \\    var proxySeen;
        \\    var proxyPrototype = new Proxy(Array.prototype, {
        \\        set: function (target, key, value, receiver) {
        \\            proxyKeys.push(String(key));
        \\            proxySeen = value;
        \\            return Reflect.set(target, key, value, receiver);
        \\        }
        \\    });
        \\    var proxyArray = [10];
        \\    Object.setPrototypeOf(proxyArray, proxyPrototype);
        \\    assert.sameValue(Array.prototype.push.call(proxyArray, proxyPayload), 2);
        \\    assert.sameValue(proxyKeys.join(","), "1");
        \\    assert.sameValue(proxySeen, proxyPayload);
        \\    assert.sameValue(proxyArray[1], proxyPayload);
        \\    assert.sameValue(hasOwn(proxyArray, "1"), true);
        \\    var nullPayload = { marker: "null" };
        \\    var nullArray = [10];
        \\    Object.setPrototypeOf(nullArray, null);
        \\    assert.sameValue(Array.prototype.push.call(nullArray, nullPayload), 2);
        \\    assert.sameValue(nullArray[1], nullPayload);
        \\    assert.sameValue(hasOwn(nullArray, "1"), true);
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "standard Array prototype guard publication and invalidation are realm local" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    _ = try js.eval(
        \\globalThis.__arrayGuardOther = $262.createRealm().global;
        \\globalThis.__arrayGuardPrototypeMutation = $262.createRealm().global;
        \\globalThis.__arrayGuardFailedPrototypeMutation = $262.createRealm().global;
        \\globalThis.__arrayGuardOomMutation = $262.createRealm().global;
    );

    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    const other_key = try js.runtime.internAtom("__arrayGuardOther");
    const other_value = try global.getProperty(other_key);
    const other_global = try core.Object.expect(other_value);
    const prototype_mutation_key = try js.runtime.internAtom("__arrayGuardPrototypeMutation");
    const prototype_mutation_value = try global.getProperty(prototype_mutation_key);
    const prototype_mutation_global = try core.Object.expect(prototype_mutation_value);
    const failed_prototype_mutation_key = try js.runtime.internAtom("__arrayGuardFailedPrototypeMutation");
    const failed_prototype_mutation_value = try global.getProperty(failed_prototype_mutation_key);
    const failed_prototype_mutation_global = try core.Object.expect(failed_prototype_mutation_value);
    const oom_mutation_key = try js.runtime.internAtom("__arrayGuardOomMutation");
    const oom_mutation_value = try global.getProperty(oom_mutation_key);
    const oom_mutation_global = try core.Object.expect(oom_mutation_value);

    const local_array_value = global.cachedRealmValue(js.runtime, .array_prototype) orelse return error.TestUnexpectedResult;
    const other_array_value = other_global.cachedRealmValue(js.runtime, .array_prototype) orelse return error.TestUnexpectedResult;
    const prototype_mutation_array_value = prototype_mutation_global.cachedRealmValue(js.runtime, .array_prototype) orelse return error.TestUnexpectedResult;
    const failed_prototype_mutation_array_value = failed_prototype_mutation_global.cachedRealmValue(js.runtime, .array_prototype) orelse return error.TestUnexpectedResult;
    const oom_mutation_array_value = oom_mutation_global.cachedRealmValue(js.runtime, .array_prototype) orelse return error.TestUnexpectedResult;
    const oom_mutation_object_value = oom_mutation_global.cachedRealmValue(js.runtime, .object_prototype) orelse return error.TestUnexpectedResult;
    const local_array = try core.Object.expect(local_array_value);
    const other_array = try core.Object.expect(other_array_value);
    const prototype_mutation_array = try core.Object.expect(prototype_mutation_array_value);
    const failed_prototype_mutation_array = try core.Object.expect(failed_prototype_mutation_array_value);
    const oom_mutation_array = try core.Object.expect(oom_mutation_array_value);
    const oom_mutation_object = try core.Object.expect(oom_mutation_object_value);
    try std.testing.expect(local_array.isStandardArrayPrototype());
    try std.testing.expect(other_array.isStandardArrayPrototype());
    try std.testing.expect(prototype_mutation_array.isStandardArrayPrototype());
    try std.testing.expect(failed_prototype_mutation_array.isStandardArrayPrototype());
    try std.testing.expect(oom_mutation_array.isStandardArrayPrototype());

    // Force the property mutation to allocate by sharing the current shape.
    // Guard invalidation must happen before that allocation and remain sticky
    // even though the indexed property itself is rolled back on OOM.
    const pinned_oom_shape = oom_mutation_object.shape_ref;
    pinned_oom_shape.markShared();
    const index_zero = core.Atom.taggedInt(0);
    // Injecting an allocation failure, not testing the collector: see
    // `suppressLimitCollectionForTest`.
    js.runtime.suppressLimitCollectionForTest(true);
    defer js.runtime.suppressLimitCollectionForTest(false);
    js.runtime.setNativeBytesLimitForTest(js.runtime.allocation_diagnostics.allocated_bytes);
    defer js.runtime.setNativeBytesLimitForTest(null);
    try std.testing.expectError(
        error.OutOfMemory,
        oom_mutation_object.defineOwnProperty(
            js.runtime,
            index_zero,
            core.Descriptor.data(core.JSValue.int32(1), .all),
        ),
    );
    js.runtime.setNativeBytesLimitForTest(null);
    try std.testing.expect(!oom_mutation_object.hasOwnProperty(index_zero));
    try std.testing.expect(!oom_mutation_array.isStandardArrayPrototype());
    try std.testing.expect(local_array.isStandardArrayPrototype());
    try std.testing.expect(other_array.isStandardArrayPrototype());

    // QuickJS's realm guard invalidation is deliberately narrower than the
    // full ArrayIndex grammar: only tagged integer atoms (0...INT32_MAX)
    // poison the marker. A high index string and a non-canonical numeric name
    // still update ordinary lookup summaries without disabling dense append.
    _ = try js.eval(
        \\__arrayGuardOther.Object.defineProperty(__arrayGuardOther.Object.prototype, "2147483648", { value: 1, configurable: true });
        \\delete __arrayGuardOther.Object.prototype["2147483648"];
        \\__arrayGuardOther.Object.defineProperty(__arrayGuardOther.Array.prototype, "2147483648", { value: 1, configurable: true });
        \\delete __arrayGuardOther.Array.prototype["2147483648"];
        \\__arrayGuardOther.Object.defineProperty(__arrayGuardOther.Object.prototype, "01", { value: 1, configurable: true });
        \\delete __arrayGuardOther.Object.prototype["01"];
        \\__arrayGuardOther.Object.defineProperty(__arrayGuardOther.Array.prototype, "named", { value: 1, configurable: true });
        \\delete __arrayGuardOther.Array.prototype.named;
        \\var __arrayGuardSymbol = __arrayGuardOther.Symbol("guard");
        \\__arrayGuardOther.Object.defineProperty(__arrayGuardOther.Array.prototype, __arrayGuardSymbol, { value: 1, configurable: true });
        \\delete __arrayGuardOther.Array.prototype[__arrayGuardSymbol];
    );
    try std.testing.expect(other_array.isStandardArrayPrototype());

    _ = try js.eval(
        \\Object.defineProperty(Array.prototype, "0", { value: 1, configurable: true });
        \\delete Array.prototype[0];
    );
    try std.testing.expect(!local_array.isStandardArrayPrototype());
    try std.testing.expect(other_array.isStandardArrayPrototype());
    try std.testing.expect(prototype_mutation_array.isStandardArrayPrototype());

    _ = try js.eval(
        \\__arrayGuardOther.eval("Object.defineProperty(Object.prototype, '0', { value: 2, configurable: true }); delete Object.prototype[0];");
    );
    try std.testing.expect(!local_array.isStandardArrayPrototype());
    try std.testing.expect(!other_array.isStandardArrayPrototype());
    try std.testing.expect(prototype_mutation_array.isStandardArrayPrototype());

    _ = try js.eval(
        \\__arrayGuardPrototypeMutation.Object.setPrototypeOf(
        \\    __arrayGuardPrototypeMutation.Array.prototype,
        \\    __arrayGuardPrototypeMutation.Object.getPrototypeOf(__arrayGuardPrototypeMutation.Array.prototype)
        \\);
    );
    try std.testing.expect(prototype_mutation_array.isStandardArrayPrototype());

    _ = try js.eval(
        \\__arrayGuardFailedPrototypeMutation.Object.preventExtensions(__arrayGuardFailedPrototypeMutation.Array.prototype);
        \\var __arrayGuardMutationRejected = false;
        \\try {
        \\    __arrayGuardFailedPrototypeMutation.Object.setPrototypeOf(__arrayGuardFailedPrototypeMutation.Array.prototype, null);
        \\} catch (error) {
        \\    __arrayGuardMutationRejected = error.name === "TypeError";
        \\}
        \\if (!__arrayGuardMutationRejected) throw new Error("expected cross-realm TypeError");
    );
    try std.testing.expect(failed_prototype_mutation_array.isStandardArrayPrototype());

    _ = try js.eval(
        \\__arrayGuardPrototypeMutation.Object.setPrototypeOf(__arrayGuardPrototypeMutation.Array.prototype, null);
    );
    try std.testing.expect(!prototype_mutation_array.isStandardArrayPrototype());
}

test "Array.prototype.push field2 fast path preserves observable guards" {
    try helpers.expectPrints(
        \\let fast = [];
        \\for (let i = 0; i < 8; i++) fast.push(i);
        \\print(fast.length, fast[0], fast[7]);
        \\print(eval("let completion=[]; for (let i=0; i<4; i++) completion.push(i);"));
        \\print(eval("let skipped=[]; for (let i=4; i<4; i++) skipped.push(i);"));
        \\let saved = Array.prototype.push;
        \\try {
        \\  let calls = 0;
        \\  Array.prototype.push = function(v) { calls++; return 123; };
        \\  let custom = [];
        \\  print(custom.push(9), custom.length, calls);
        \\  let customLoop = [];
        \\  for (let i = 0; i < 3; i++) customLoop.push(i);
        \\  print(customLoop.length, calls);
        \\} finally {
        \\  Array.prototype.push = saved;
        \\}
        \\let own = [];
        \\own.push = function(v) { return 77; };
        \\print(own.push(1), own.length);
        \\let locked = [];
        \\Object.defineProperty(locked, "length", { writable: false });
        \\try { locked.push(1); print("locked-ok"); } catch (e) { print(e instanceof TypeError, locked.length); }
        \\let lockedLoop = [];
        \\Object.defineProperty(lockedLoop, "length", { writable: false });
        \\try { for (let i = 0; i < 2; i++) lockedLoop.push(i); print("locked-loop-ok"); } catch (e) { print(e instanceof TypeError, lockedLoop.length); }
    , "8 0 7\n4\nundefined\n123 0 1\n0 4\n77 0\ntrue 0\ntrue 0\n");
}

test "RegExp literal test range fast path preserves observable guards" {
    try helpers.expectPrints(
        \\let c = 0;
        \\for (let i = 0; i < 8; i++) if (/a+b/.test("aaab")) c++;
        \\print(c);
        \\let miss = 0;
        \\for (let i = 0; i < 8; i++) if (/z+/.test("aaab")) miss++;
        \\print(miss);
        \\let saved = RegExp.prototype.test;
        \\try {
        \\  let calls = 0;
        \\  RegExp.prototype.test = function(s) { calls++; return false; };
        \\  let custom = 0;
        \\  for (let i = 0; i < 3; i++) if (/a+b/.test("aaab")) custom++;
        \\  print(custom, calls);
        \\} finally {
        \\  RegExp.prototype.test = saved;
        \\}
        \\let globalFlag = 0;
        \\for (let i = 0; i < 3; i++) if (/a/g.test("a")) globalFlag++;
        \\print(globalFlag);
    , "8\n0\n0 3\n3\n");
}

test "sparse array literal fast paths preserve holes and length semantics" {
    try helpers.expectPrints(
        \\"use strict";
        \\let a = [1, , 3];
        \\print(a.length, 0 in a, 1 in a, 2 in a, a[1] === undefined);
        \\let b = [, ,];
        \\print(b.length, 0 in b, 1 in b);
        \\let c = [1];
        \\Object.defineProperty(c, "0", { configurable: false });
        \\try { c.length = 0; print("shrink-ok"); } catch (e) { print("shrink-err"); }
        \\print(c.length, c[0]);
        \\c.length = 2;
        \\print(c.length, c[0]);
        \\let calls = 0;
        \\function sideEffect() { calls++; return 3; }
        \\let sum = 0;
        \\for (let i = 0; i < 4; i++) { const d = [1, , sideEffect()]; sum += d.length; }
        \\print(sum, calls);
    , "3 true false true true\n2 false false\nshrink-err\n1 1\n2 1\n12 4\n");
}

test "sparse array literal length add range fast path collapses loop opcodes" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var profile = core.OpcodeProfile{};
    js.runtime.opcode_profile = &profile;
    defer js.runtime.opcode_profile = null;

    // The opcode-shape assertions below do not depend on the trip count.
    // Under ZJS_GC_STRESS every safepoint collects, and 50 000 trips made this
    // the slowest test of the gc-stress run (46 s on its shard); a tenth of
    // the count exercises the same path.
    const iterations: usize = if (core.gc.forensics.stressing()) 5_000 else 50_000;
    const source = try std.fmt.allocPrint(std.testing.allocator,
        \\let s = 0;
        \\for (let i = 0; i < {d}; i++) {{ const a = [1, , 3]; s += a.length; }}
        \\print(s);
    , .{iterations});
    defer std.testing.allocator.free(source);
    const expected = try std.fmt.allocPrint(std.testing.allocator, "{d}\n", .{iterations * 3});
    defer std.testing.allocator.free(expected);

    var output_buffer: [32]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOutput(source, &stream);

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings(expected, stream.buffered());
    try std.testing.expect(profile.totalOpcodeCount() <= 20);
    try std.testing.expectEqual(@as(u64, 0), profile.count[op.array_from]);
    try std.testing.expectEqual(@as(u64, 0), profile.count[op.define_field]);
    try std.testing.expectEqual(@as(u64, 0), profile.count[op.get_length]);
    try std.testing.expectEqual(@as(u64, 0), profile.count[op.add]);
}

test "collection constructors iterate their array argument, not index it" {
    // new Set/Map/WeakSet/WeakMap took a dense indexed read whenever the
    // argument was an Array, keyed on isArray() alone. So an array carrying
    // its own @@iterator, or a patched %ArrayIteratorPrototype%.next, was
    // silently indexed — while spread, for-of, Array.from, destructuring and
    // yield* in the SAME process honoured it. The dense read now happens only
    // behind the guard that spread already used.
    // A dedicated engine, not the shared one: draining a generator-backed
    // iterable into a collection on the process-lifetime engine trips a
    // pre-existing use-after-free in a LATER test (STATUS.md, "Known
    // defects"). That defect is independent of what this test covers.
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var output_buffer: [256]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOutput(
        \\const a = [1, 2, 3];
        \\a[Symbol.iterator] = function* () { yield 9; yield 8; };
        \\print(JSON.stringify([...new Set(a)]));
        \\const pairs = [[1, "a"]];
        \\pairs[Symbol.iterator] = function* () { yield [7, "z"]; };
        \\print(JSON.stringify([...new Map(pairs)]));
        \\const AIP = Object.getPrototypeOf([].values());
        \\const saved = AIP.next;
        \\let n = 0;
        \\AIP.next = function () { return n++ < 2 ? { done: false, value: 100 + n } : { done: true }; };
        \\const patched = JSON.stringify([...new Set([1, 2, 3])]);
        \\AIP.next = saved;
        \\print(patched);
        \\print(JSON.stringify([...new Set([1, 2, 2, 3])]), JSON.stringify([...new Set([1, , 3])]));
    , &stream);

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings(
        \\[9,8]
        \\[[7,"z"]]
        \\[101,102]
        \\[1,2,3] [1,null,3]
        \\
    , stream.buffered());
}

test "collection constructors do not bulk fill past an overridable adder" {
    // The dense bulk fill for `new Set(array)` calls the adder once per element
    // but advances the iterator's cursor only once, at the end, and skips
    // IteratorClose when an adder throws. Both are observable as soon as the
    // adder is user code: a subclass `add` that peeks at the iterator saw a
    // cursor still at 0 (`peek 1` instead of `peek 2`, and every element rather
    // than every other one), and a subclass `add` that throws let the error
    // escape without running the iterator's `return`. The guard now also
    // requires the adder to be the builtin, which is what makes a whole batch
    // unobservable; QuickJS agrees line for line with the expectation below.
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var output_buffer: [256]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOutput(
        \\const it = [1, 2, 3][Symbol.iterator]();
        \\let peeked = null;
        \\const seen = [];
        \\class Peeker extends Set {
        \\  add(v) {
        \\    seen.push(v);
        \\    if (peeked === null) peeked = it.next().value;
        \\    return super.add(v);
        \\  }
        \\}
        \\new Peeker(it);
        \\print(peeked, JSON.stringify(seen));
        \\let closed = 0;
        \\const it2 = [1, 2, 3][Symbol.iterator]();
        \\it2.return = function () { closed++; return { done: true }; };
        \\class Thrower extends Set { add() { throw new Error("boom"); } }
        \\try { new Thrower(it2); } catch (e) {}
        \\print(closed);
        \\print(JSON.stringify([...new Set([1, 2, 3])]));
    , &stream);

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings(
        \\2 [1,3]
        \\1
        \\[1,2,3]
        \\
    , stream.buffered());
}

test "builtin iterator prototypes survive replacing globalThis.Iterator" {
    // %IteratorPrototype% is a realm intrinsic. It used to be resolved by
    // walking the writable `globalThis.Iterator` binding and reading
    // `.prototype`, so the first thing every Iterator-Helpers polyfill does --
    // assign that binding -- detached every lazily-built builtin iterator
    // prototype from it. `[...map.entries()]` threw TypeError and
    // `Array.from(str.matchAll(re))` silently returned []. Deleting the
    // binding was worse: two copies of the resolver invented two DIFFERENT
    // synthetic bases, so Map and Array iterators stopped sharing one.

    try helpers.expectPrints(
        \\const saved = globalThis.Iterator;
        \\const grandparent = (it) => Object.getPrototypeOf(Object.getPrototypeOf(it));
        \\globalThis.Iterator = { prototype: { FAKE: 1 } };
        \\print(JSON.stringify([...new Map([[1, 2]]).entries()]));
        \\print(JSON.stringify([...new Set([1]).values()]), JSON.stringify([...[3, 4].values()]));
        \\print(JSON.stringify([...("ab")[Symbol.iterator]()]), Array.from("a".matchAll(/a/g)).length);
        \\print(grandparent(new Map().entries()) === grandparent([1].values()));
        \\delete globalThis.Iterator;
        \\print(JSON.stringify([...new Map([[5, 6]]).entries()]), JSON.stringify([...[9].values()]));
        \\print(grandparent(new Set().values()) === grandparent("x"[Symbol.iterator]()));
        \\globalThis.Iterator = saved;
    ,
        \\[[1,2]]
        \\[1] [3,4]
        \\["a","b"] 1
        \\true
        \\[[5,6]] [9]
        \\true
        \\
    );
}

test "Array.of and Array.from run a Proxy constructor's construct trap" {
    // IsConstructor(C) had two implementations in the tree. The one the
    // Array.of / Array.from / Array.fromAsync / %TypedArray% static entries
    // used fell off its last branch with `class_id == c_closure`, so every
    // Proxy answered false: the trap never fired and a plain Array was
    // fabricated instead of the constructor's result. They now share the one
    // implementation that has a Proxy arm.

    try helpers.expectPrints(
        \\function probe(run) {
        \\  let hits = 0;
        \\  const P = new Proxy(function C() { this.tag = "t"; }, {
        \\    construct(t, a, nt) { hits++; return Reflect.construct(t, a, nt); }
        \\  });
        \\  const r = run(P);
        \\  return hits + ":" + r.tag + ":" + r.length;
        \\}
        \\print(probe((P) => Array.of.call(P, 1, 2)));
        \\print(probe((P) => Array.from.call(P, [7, 8])));
        \\print(Array.of.call(new Proxy(Array, {}), 1).length);
        \\print(Array.of.call(new Proxy(() => {}, {}), 1) instanceof Array);
    , "1:t:2\n1:t:2\n1\ntrue\n");
}

test "array for-of fast path preserves iterator observability" {
    try helpers.expectPrintsFresh(
        \\let s = 0;
        \\for (let x of [1, 2, 3]) s += x;
        \\print(s);
        \\let a = [1, , 3];
        \\Object.prototype[1] = 9;
        \\let inherited = 0;
        \\for (let x of a) inherited += x;
        \\delete Object.prototype[1];
        \\print(inherited);
        \\let calls = 0;
        \\const proto = Object.getPrototypeOf([][Symbol.iterator]());
        \\const saved = proto.next;
        \\proto.next = function() { calls++; return saved.call(this); };
        \\let patched = 0;
        \\for (let x of [4, 5]) patched += x;
        \\proto.next = saved;
        \\print(patched, calls);
        \\let keys = "";
        \\for (let k of [10, 20].keys()) keys += k;
        \\print(keys);
    , "6\n13\n9 3\n01\n");
}

test "dense array indexed append range preserves ordinary set guards" {
    try helpers.expectPrintsFresh(
        \\let fast = [];
        \\for (let i = 0; i < 8; i++) fast[i] = i;
        \\let sum = 0;
        \\for (let i = 0; i < fast.length; i++) sum += fast[i];
        \\print(fast.length, sum, fast[7]);
        \\print(eval("let completionArray=[]; for (let i=0; i<4; i++) completionArray[i]=i;"));
        \\print(eval("let skippedArray=[]; for (let i=4; i<4; i++) skippedArray[i]=i;"));
        \\print(eval("let contentArray=[]; for (let i=0; i<4; i++) contentArray[i]=i; contentArray.join(',');"));
        \\let masked = [];
        \\let maskedSum = 0;
        \\for (let i = 0; i < 8; i++) masked[i] = (i * 7) & 255;
        \\for (let i = 0; i < masked.length; i++) maskedSum += masked[i];
        \\print(masked.length, masked[0], masked[7], maskedSum);
        \\function varMasked() {
        \\  var values = [];
        \\  for (var i = 0; i < 8; i++) values[i] = (i * 7) & 255;
        \\  return values.length + ":" + values[0] + ":" + values[7];
        \\}
        \\print(varMasked());
        \\let seen = "";
        \\Object.defineProperty(Array.prototype, "0", {
        \\  set: function(v) { seen += v + ":"; },
        \\  get: function() { return 99; },
        \\  configurable: true
        \\});
        \\let guarded = [];
        \\for (let i = 0; i < 2; i++) guarded[i] = i;
        \\print(seen);
        \\print(guarded.length);
        \\print(guarded[0]);
        \\print(Object.prototype.hasOwnProperty.call(guarded, "0"));
        \\let maskedGuarded = [];
        \\for (let i = 0; i < 2; i++) maskedGuarded[i] = (i * 7) & 255;
        \\print(seen);
        \\print(maskedGuarded.length);
        \\print(maskedGuarded[0]);
        \\print(Object.prototype.hasOwnProperty.call(maskedGuarded, "0"));
        \\print(maskedGuarded[1]);
        \\function varMaskedGuarded() {
        \\  var values = [];
        \\  for (var i = 0; i < 2; i++) values[i] = (i * 7) & 255;
        \\  print(seen);
        \\  print(values.length);
        \\  print(values[0]);
        \\  print(Object.prototype.hasOwnProperty.call(values, "0"));
        \\  print(values[1]);
        \\}
        \\varMaskedGuarded();
        \\let overwrite = [0,1,2,3,4,5,6,7];
        \\for (let i = 0; i < 1000; i++) overwrite[i & 7] = i;
        \\print(overwrite[0], overwrite[7], overwrite.join(","));
        \\print(eval("let overwriteEval=[0,1,2,3,4,5,6,7]; for (let i=0; i<10; i++) overwriteEval[i&7]=i;"));
        \\let guardedOverwrite = [,1,2,3,4,5,6,7];
        \\for (let i = 0; i < 8; i++) guardedOverwrite[i & 7] = i;
        \\print(seen);
        \\print(guardedOverwrite.length);
        \\print(guardedOverwrite[0]);
        \\print(Object.prototype.hasOwnProperty.call(guardedOverwrite, "0"));
        \\print(guardedOverwrite[7]);
        \\delete Array.prototype[0];
    , "8 28 7\n3\nundefined\n0,1,2,3\n8 0 49 196\n8:0:49\n0:\n2\n99\nfalse\n0:0:\n2\n99\nfalse\n7\n0:0:0:\n2\n99\nfalse\n7\n992 999 992,993,994,995,996,997,998,999\n9\n0:0:0:0:\n8\n99\nfalse\n7\n");
}

test "array map simple callback range preserves closed induction and completion" {
    try helpers.expectPrints(
        \\const a = [1,2,3,4,5,6,7,8,9,10];
        \\let out;
        \\for (let i = 0; i < 100; i++) out = a.map(x => x + 1);
        \\print(out.length, out[0], out[9]);
        \\print(eval("const e=[1,2]; let r; for (let j=0; j<4; j++) r=e.map(x=>x+1);"));
        \\print(eval("const s=[1,2]; let r; for (let k=4; k<4; k++) r=s.map(x=>x+1);"));
    , "10 2 11\n[ 2, 3 ]\nundefined\n");
}

test "global var induction add range preserves completion" {
    try helpers.expectPrints(
        \\var sum = 0;
        \\for (var i = 0; i < 1000; i++) sum += i;
        \\print(sum, i);
        \\print(eval("var evalSum=0; for (var j=0; j<4; j++) evalSum += j;"));
        \\print(eval("var skippedSum=0; for (var k=4; k<4; k++) skippedSum += k;"));
    , "499500 1000\n6\nundefined\n");
}

test "global write induction range preserves strict writable semantics" {
    try helpers.expectPrints(
        \\"use strict";
        \\var g = -1;
        \\for (let i = 0; i < 1000; i++) g = i;
        \\print(g);
        \\var skipped = 7;
        \\for (let j = 5; j < 5; j++) skipped = j;
        \\print(skipped);
        \\Object.defineProperty(globalThis, "roGlobalLoop", { value: 1, writable: false, configurable: true });
        \\try {
        \\  for (let k = 0; k < 3; k++) roGlobalLoop = k;
        \\} catch (e) {
        \\  print(e.name, roGlobalLoop);
        \\}
        \\delete globalThis.roGlobalLoop;
        \\print(eval("var eg = -1; for (let i = 0; i < 4; i++) eg = i;"));
        \\print(eval("var eg2 = -1; for (let j = 4; j < 4; j++) eg2 = j;"));
    , "999\n7\nTypeError 1\n3\nundefined\n");
}

test "short BigInt induction add range preserves completion" {
    try helpers.expectPrints(
        \\let x = 0n;
        \\for (let i = 0n; i < 4n; i++) x += i;
        \\print(x);
        \\print(eval("let y=0n; for (let j=0n; j<4n; j++) y += j;"));
        \\print(eval("let z=0n; for (let k=4n; k<4n; k++) z += k;"));
    , "6n\n6n\nundefined\n");
}

test "escaped direct eval function keeps script referrer for dynamic import" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const root_path = "/fixture/scripts/main.mjs";
    const modules = [_]helpers.MemoryModule{
        .{ .specifier = "./dep.js", .path = "/fixture/scripts/dep.js", .source = "export const answer = 42;" },
    };
    var host = helpers.MemoryModules{ .modules = &modules, .expected_referrer = root_path };

    var output_buffer: [64]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalModuleGraphInMemory(
        \\var escaped;
        \\function createLoader() {
        \\  escaped = eval("eval(\"(function load(){ return import('./dep.js'); })\")");
        \\}
        \\createLoader();
        \\escaped().then(
        \\  function(namespace) { print(namespace.answer); },
        \\  function(error) { print(error.name); }
        \\);
    ,
        &stream,
        root_path,
        &host,
        std.testing.allocator,
    );

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expect(host.saw_expected_referrer);
    try std.testing.expectEqualStrings("42\n", stream.buffered());
}

test "escaped direct eval function keeps eval stack filename" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    var output_buffer: [1]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOptions(
        \\function createThrower() {
        \\  return eval("(function evalThrower(){ throw new Error('boom'); })");
        \\}
        \\var escaped = createThrower();
        \\var stack;
        \\try { escaped(); } catch (error) { stack = error.stack; }
        \\assert.sameValue(typeof stack, "string");
        \\assert.sameValue(stack.indexOf("<eval>") >= 0, true);
    , .{
        .output = &stream,
        .mode = .script,
        .filename = "/fixture/scripts/original.js",
    });

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings("", stream.buffered());
}

test "direct and indirect eval regexp literals share the generic parser semantics" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\function checkPair(exact, terminated) {
        \\  assert.sameValue(exact.source, terminated.source);
        \\  assert.sameValue(exact.flags, terminated.flags);
        \\  assert.sameValue(exact !== terminated, true);
        \\  assert.sameValue(Object.getPrototypeOf(exact), Object.getPrototypeOf(terminated));
        \\}
        \\checkPair(eval("/a/gi"), eval("/a/gi;"));
        \\const indirect = (0, eval);
        \\checkPair(indirect("/b/m"), indirect("/b/m;"));
        \\for (const source of ["/(/", "/(/;"]) {
        \\  let syntax = false;
        \\  try { eval(source); } catch (error) { syntax = error instanceof SyntaxError; }
        \\  assert.sameValue(syntax, true);
        \\}
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "direct eval expression completion does not depend on a source terminator" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\function probe() {
        \\  assert.sameValue(eval('"value"'), eval('"value";'));
        \\  assert.sameValue(eval("this"), eval("this;"));
        \\}
        \\probe.call({ marker: 1 });
        \\const sloppy = (function named() {
        \\  const exact = eval("named = 0");
        \\  const terminated = eval("named = 0;");
        \\  return [exact, terminated, typeof named];
        \\})();
        \\assert.sameValue(sloppy[0], 0);
        \\assert.sameValue(sloppy[1], 0);
        \\assert.sameValue(sloppy[2], "function");
        \\for (const source of ["named = 0", "named = 0;"]) {
        \\  let typeError = false;
        \\  try { (function named() { "use strict"; eval(source); })(); }
        \\  catch (error) { typeError = error instanceof TypeError; }
        \\  assert.sameValue(typeError, true);
        \\}
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "test262 frontmatter comments do not change engine strict mode" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var output_buffer: [8]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOutput(
        \\/*---
        \\flags: [onlyStrict]
        \\---*/
        \\function acceptsEval(eval) { return eval; }
        \\print(acceptsEval(1));
    , &stream);

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings("1\n", stream.buffered());
}

test "Engine function global data IC preserves binding guards" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\globalThis.__zjsGlobalDataIcRead = 1;
        \\function __zjsGlobalDataIcReadFn() { return __zjsGlobalDataIcRead; }
        \\assert.sameValue(__zjsGlobalDataIcReadFn(), 1);
        \\assert.sameValue(__zjsGlobalDataIcReadFn(), 1);
        \\globalThis.__zjsGlobalDataIcRead = 7;
        \\assert.sameValue(__zjsGlobalDataIcReadFn(), 7);
        \\
        \\globalThis.__zjsGlobalDataIcAccessor = 1;
        \\function __zjsGlobalDataIcAccessorFn() { return __zjsGlobalDataIcAccessor; }
        \\assert.sameValue(__zjsGlobalDataIcAccessorFn(), 1);
        \\assert.sameValue(__zjsGlobalDataIcAccessorFn(), 1);
        \\var __zjsGlobalDataIcAccessorCalls = 0;
        \\Object.defineProperty(globalThis, "__zjsGlobalDataIcAccessor", {
        \\    get: function() { __zjsGlobalDataIcAccessorCalls++; return 42; },
        \\    configurable: true
        \\});
        \\assert.sameValue(__zjsGlobalDataIcAccessorFn(), 42);
        \\assert.sameValue(__zjsGlobalDataIcAccessorCalls, 1);
        \\delete globalThis.__zjsGlobalDataIcAccessor;
        \\
        \\let __zjsGlobalDataIcLexical = 3;
        \\globalThis.__zjsGlobalDataIcLexical = 1;
        \\function __zjsGlobalDataIcLexicalFn() { return __zjsGlobalDataIcLexical; }
        \\assert.sameValue(__zjsGlobalDataIcLexicalFn(), 3);
        \\assert.sameValue(globalThis.__zjsGlobalDataIcLexical, 1);
        \\delete globalThis.__zjsGlobalDataIcLexical;
        \\
        \\globalThis.__zjsGlobalDataIcSelf = 5;
        \\var __zjsGlobalDataIcSelfRef = function __zjsGlobalDataIcSelf() {
        \\    return __zjsGlobalDataIcSelf === __zjsGlobalDataIcSelfRef;
        \\};
        \\assert.sameValue(__zjsGlobalDataIcSelfRef(), true);
        \\assert.sameValue(globalThis.__zjsGlobalDataIcSelf, 5);
        \\delete globalThis.__zjsGlobalDataIcSelf;
        \\
        \\globalThis.__zjsGlobalDataIcEval = 1;
        \\function __zjsGlobalDataIcEvalFn() {
        \\    assert.sameValue(__zjsGlobalDataIcEval, 1);
        \\    assert.sameValue(__zjsGlobalDataIcEval, 1);
        \\    eval('var __zjsGlobalDataIcEval = 9;');
        \\    __zjsGlobalDataIcEval = 10;
        \\    return __zjsGlobalDataIcEval;
        \\}
        \\assert.sameValue(__zjsGlobalDataIcEvalFn(), 10);
        \\assert.sameValue(globalThis.__zjsGlobalDataIcEval, 1);
        \\delete globalThis.__zjsGlobalDataIcEval;
        \\
        \\globalThis.__zjsGlobalDataIcRedefine = 10;
        \\function __zjsGlobalDataIcRedefineFn() { return __zjsGlobalDataIcRedefine; }
        \\assert.sameValue(__zjsGlobalDataIcRedefineFn(), 10);
        \\assert.sameValue(__zjsGlobalDataIcRedefineFn(), 10);
        \\assert.sameValue(delete globalThis.__zjsGlobalDataIcRedefine, true);
        \\globalThis.__zjsGlobalDataIcRedefine = 22;
        \\assert.sameValue(__zjsGlobalDataIcRedefineFn(), 22);
        \\delete globalThis.__zjsGlobalDataIcRedefine;
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Engine global function declarations publish through construction-time VarRef cells" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    _ = try js.eval(
        \\(0, eval)('Object.defineProperty(globalThis, "__qjsFunctionData", { value: 1, writable: false, enumerable: false, configurable: true })');
        \\(0, eval)('function __qjsFunctionData(){ return 11; }');
        \\var dataDesc = Object.getOwnPropertyDescriptor(globalThis, "__qjsFunctionData");
        \\assert.sameValue(__qjsFunctionData(), 11);
        \\assert.sameValue(dataDesc.writable, true);
        \\assert.sameValue(dataDesc.enumerable, true);
        \\assert.sameValue(dataDesc.configurable, true);
        \\(0, eval)('Object.defineProperty(globalThis, "__qjsFunctionAccessor", { get: function(){ return 1; }, configurable: true })');
        \\(0, eval)('function __qjsFunctionAccessor(){ return 12; }');
        \\var accessorDesc = Object.getOwnPropertyDescriptor(globalThis, "__qjsFunctionAccessor");
        \\assert.sameValue(__qjsFunctionAccessor(), 12);
        \\assert.sameValue(accessorDesc.writable, true);
        \\assert.sameValue(accessorDesc.enumerable, true);
        \\assert.sameValue(accessorDesc.configurable, true);
        \\(0, eval)('Object.defineProperty(globalThis, "__qjsFunctionFixed", { value: 1, writable: true, enumerable: true, configurable: false })');
        \\(0, eval)('function __qjsFunctionFixed(){ return 13; }');
        \\var fixedDesc = Object.getOwnPropertyDescriptor(globalThis, "__qjsFunctionFixed");
        \\assert.sameValue(__qjsFunctionFixed(), 13);
        \\assert.sameValue(fixedDesc.writable, true);
        \\assert.sameValue(fixedDesc.enumerable, true);
        \\assert.sameValue(fixedDesc.configurable, false);
    );

    _ = try js.eval(
        \\Object.defineProperty(globalThis, "__qjsScriptFunction", { value: 1, writable: false, enumerable: false, configurable: true });
    );
    _ = try js.eval(
        \\function __qjsScriptFunction(){ return 14; }
        \\var scriptDesc = Object.getOwnPropertyDescriptor(globalThis, "__qjsScriptFunction");
        \\assert.sameValue(__qjsScriptFunction(), 14);
        \\assert.sameValue(scriptDesc.writable, true);
        \\assert.sameValue(scriptDesc.enumerable, true);
        \\assert.sameValue(scriptDesc.configurable, false);
    );
}

test "cross-realm construction uses class prototype state without observable realm keys" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function () {
        \\    var R = $262.createRealm().global;
        \\    function realmKeys(value) {
        \\        return Object.getOwnPropertyNames(value).filter(function (name) {
        \\            return name.indexOf("__realm_") === 0;
        \\        });
        \\    }
        \\    var f = R.Function("return Object");
        \\    assert.sameValue(f(), R.Object);
        \\    assert.sameValue(Object.getPrototypeOf(f), R.Function.prototype);
        \\    assert.sameValue(realmKeys(R.Function).length, 0);
        \\    assert.sameValue(realmKeys(f).length, 0);
        \\    assert.sameValue(Object.keys(R.Function).filter(function (name) {
        \\        return name.indexOf("__realm_") === 0;
        \\    }).length, 0);
        \\    assert.sameValue(Object.keys(f).filter(function (name) {
        \\        return name.indexOf("__realm_") === 0;
        \\    }).length, 0);
        \\    var fakePrototype = {};
        \\    Object.defineProperty(R.Function, "__realm_Object_proto", {
        \\        value: fakePrototype,
        \\        writable: true,
        \\        enumerable: true,
        \\        configurable: true,
        \\    });
        \\    var copied = R.Function("return 1");
        \\    assert.sameValue(Object.prototype.hasOwnProperty.call(copied, "__realm_Object_proto"), false);
        \\    var gets = 0;
        \\    var newTarget = new Proxy(copied, {
        \\        get: function (target, key) {
        \\            gets++;
        \\            if (key === "prototype") return 0;
        \\            return target[key];
        \\        },
        \\    });
        \\    var value = Reflect.construct(Object, [], newTarget);
        \\    assert.sameValue(gets, 1);
        \\    assert.sameValue(Object.getPrototypeOf(value), R.Object.prototype);
        \\    assert.notSameValue(Object.getPrototypeOf(value), fakePrototype);
        \\    assert.sameValue(R.Function.__realm_Object_proto, fakePrototype);
        \\})();
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "Object RegExp and TypedArray use their C function Realm state" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function () {
        \\    var R = $262.createRealm().global;
        \\    assert.sameValue(Object.getPrototypeOf(R.Object("x")), R.String.prototype);
        \\    assert.sameValue(Object.getPrototypeOf(R.Object(1)), R.Number.prototype);
        \\    assert.sameValue(Object.getPrototypeOf(R.Object(true)), R.Boolean.prototype);
        \\    assert.sameValue(Object.getPrototypeOf(R.Object(1n)), R.BigInt.prototype);
        \\    var remoteSymbol = R.Symbol("remote");
        \\    assert.sameValue(Object.getPrototypeOf(R.Object(remoteSymbol)), R.Symbol.prototype);
        \\
        \\    var originalTypeErrorPrototype = R.TypeError.prototype;
        \\    var sourceGetter = Object.getOwnPropertyDescriptor(R.RegExp.prototype, "source").get;
        \\    R.TypeError = function ReplacementTypeError() {};
        \\    var regexpError;
        \\    try { sourceGetter.call({}); } catch (error) { regexpError = error; }
        \\    assert.sameValue(Object.getPrototypeOf(regexpError), originalTypeErrorPrototype);
        \\    assert.notSameValue(Object.getPrototypeOf(regexpError), TypeError.prototype);
        \\
        \\    function NewTarget() {}
        \\    NewTarget.prototype = { marker: "result" };
        \\    var typed = Reflect.construct(R.Uint8Array, [4], NewTarget);
        \\    var bufferGetter = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(R.Uint8Array.prototype), "buffer").get;
        \\    var backing = bufferGetter.call(typed);
        \\    assert.sameValue(Object.getPrototypeOf(typed), NewTarget.prototype);
        \\    assert.sameValue(Object.getPrototypeOf(backing), R.ArrayBuffer.prototype);
        \\    assert.notSameValue(Object.getPrototypeOf(backing), ArrayBuffer.prototype);
        \\})();
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "native builtin records use callee realm for errors and created objects" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function () {
        \\    var other = $262.createRealm().global;
        \\    var obj = {};
        \\    var wrapped = other.Object.create(obj);
        \\    assert.throws(TypeError, function () {
        \\        Object.setPrototypeOf(obj, wrapped);
        \\    });
        \\    assert.throws(other.TypeError, function () {
        \\        other.Object.setPrototypeOf(obj, wrapped);
        \\    });
        \\    var keys = other.Object.keys({ a: 1 });
        \\    assert.sameValue(Object.getPrototypeOf(keys), other.Array.prototype);
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

fn nativeThrowsTypeError(_: *core.JSContext, _: core.JSValue, _: []const core.JSValue) core.errors.HostError!core.JSValue {
    return error.TypeError;
}

fn mutateHeldCollectionThenThrow(rt: *core.JSRuntime, map_value: core.JSValue, key: core.JSValue) !void {
    const value = try engine.exec.value_ops.createStringValue(rt, "mutated");
    _ = try engine.exec.collection_ops.methodCall(rt, map_value, 1, &.{ key, value });
    return error.JSException;
}

test "collection callback adapter materializes errors in its explicit realm" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const caller = try core.JSContext.create(rt, .{});
    defer caller.destroy();
    const caller_global = try engine.exec.zjs_vm.contextGlobal(caller);
    const callback_realm = try core.JSContext.create(rt, .{});
    defer callback_realm.destroy();
    const callback_global = try engine.exec.zjs_vm.contextGlobal(callback_realm);

    const callback = try testNativeCallback(callback_realm, "throwsTypeError", nativeThrowsTypeError);

    const callback_host = engine.exec.collection_adapter.callbackHost(callback_realm, &.{});
    try std.testing.expectError(
        error.JSException,
        callback_host.callWithThis(callback, core.JSValue.undefinedValue(), &.{}),
    );
    try std.testing.expect(callback_realm.hasException());

    const error_value = callback_realm.takeException();
    const error_object = try core.Object.expect(error_value);
    const caller_type_error = engine.exec.object_ops.constructorPrototypeFromGlobal(rt, caller_global, "TypeError") orelse
        return error.TestUnexpectedResult;
    const callback_type_error = engine.exec.object_ops.constructorPrototypeFromGlobal(rt, callback_global, "TypeError") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(callback_type_error, error_object.getPrototype().?);
    try std.testing.expect(caller_type_error != callback_type_error);
}

test "collection callback adapter requires a Realm global for JS [[Call]]" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();

    const callback = (try core.Object.create(rt, core.class.ids.c_function, null)).value();
    const callback_host = engine.exec.collection_adapter.callbackHost(ctx, &.{});
    try std.testing.expectError(
        error.JSException,
        callback_host.callWithThis(callback, core.JSValue.undefinedValue(), &.{}),
    );
}

test "constructor static prototype and accessor handlers keep their callee realm" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function () {
        \\    var other = $262.createRealm().global;
        \\    try {
        \\        new other.Array(1.5);
        \\        throw new Test262Error("expected foreign Array constructor to throw");
        \\    } catch (error) {
        \\        assert.sameValue(Object.getPrototypeOf(error), other.RangeError.prototype);
        \\        assert.sameValue(error instanceof RangeError, false);
        \\    }
        \\    var parse = other.JSON.parse;
        \\    try {
        \\        parse("{");
        \\        throw new Test262Error("expected foreign JSON.parse to throw");
        \\    } catch (error) {
        \\        assert.sameValue(Object.getPrototypeOf(error), other.SyntaxError.prototype);
        \\        assert.sameValue(error instanceof SyntaxError, false);
        \\    }
        \\    var promise = other.Promise.resolve(1);
        \\    assert.sameValue(Object.getPrototypeOf(promise), other.Promise.prototype);
        \\    var capability = other.Promise.withResolvers();
        \\    assert.sameValue(Object.getPrototypeOf(capability.resolve), other.Function.prototype);
        \\    assert.sameValue(Object.getPrototypeOf(capability.reject), other.Function.prototype);
        \\    try {
        \\        other.Reflect.get(null, "x");
        \\        throw new Test262Error("expected foreign Reflect.get to throw");
        \\    } catch (error) {
        \\        assert.sameValue(Object.getPrototypeOf(error), other.TypeError.prototype);
        \\        assert.sameValue(error instanceof TypeError, false);
        \\    }
        \\    var toFixed = other.Number.prototype.toFixed;
        \\    try {
        \\        toFixed.call(1, -1);
        \\        throw new Test262Error("expected foreign Number.prototype.toFixed to throw");
        \\    } catch (error) {
        \\        assert.sameValue(Object.getPrototypeOf(error), other.RangeError.prototype);
        \\        assert.sameValue(error instanceof RangeError, false);
        \\    }
        \\    var toUpperCase = other.String.prototype.toUpperCase;
        \\    try {
        \\        toUpperCase.call(null);
        \\        throw new Test262Error("expected foreign String.prototype.toUpperCase to throw");
        \\    } catch (error) {
        \\        assert.sameValue(Object.getPrototypeOf(error), other.TypeError.prototype);
        \\        assert.sameValue(error instanceof TypeError, false);
        \\    }
        \\    var sourceGetter = Object.getOwnPropertyDescriptor(other.RegExp.prototype, "source").get;
        \\    try {
        \\        sourceGetter.call({});
        \\        throw new Test262Error("expected foreign RegExp source getter to throw");
        \\    } catch (error) {
        \\        assert.sameValue(Object.getPrototypeOf(error), other.TypeError.prototype);
        \\        assert.sameValue(error instanceof TypeError, false);
        \\    }
        \\    var iterator = other.eval("[1].values()");
        \\    var iteratorPrototype = other.eval("Object.getPrototypeOf([].values())");
        \\    assert.sameValue(Object.getPrototypeOf(iterator), iteratorPrototype);
        \\    assert.sameValue(Object.getPrototypeOf(iterator.next), other.Function.prototype);
        \\    assert.sameValue(Object.prototype.hasOwnProperty.call(iterator, "next"), false);
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "bound and proxy wrappers defer realm switching to the final target" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function () {
        \\    var other = $262.createRealm().global;
        \\    other.eval("globalThis.realmFunction = function () { return Array; }");
        \\    var bound = other.realmFunction.bind(null);
        \\    var proxy = new Proxy(other.realmFunction, {});
        \\    assert.sameValue(bound(), other.Array);
        \\    assert.sameValue(proxy(), other.Array);
        \\    var trapped = new Proxy(other.realmFunction, {
        \\        apply: function () { return Array; }
        \\    });
        \\    var trappedResult = trapped();
        \\    assert.sameValue(trappedResult, Array);
        \\    assert.notSameValue(trappedResult, other.Array);
        \\    var revoked = Proxy.revocable(other.realmFunction, {});
        \\    revoked.revoke();
        \\    try {
        \\        revoked.proxy();
        \\        throw new Error("expected revoked proxy call to throw");
        \\    } catch (error) {
        \\        assert.sameValue(Object.getPrototypeOf(error), TypeError.prototype);
        \\        assert.sameValue(error instanceof other.TypeError, false);
        \\    }
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Array species compares exact realm intrinsics without skipping wrapper gets" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function () {
        \\    var other = $262.createRealm().global;
        \\    other.eval("globalThis.NamedArray = function Array(length) { this.length = length; };");
        \\    function Species(length) { this.length = length; }
        \\    function identity(value) { return value; }
        \\
        \\    var namedGets = 0;
        \\    Object.defineProperty(other.NamedArray, Symbol.species, {
        \\        configurable: true,
        \\        get: function () { namedGets++; return Species; }
        \\    });
        \\    var named = [1, 2];
        \\    named.constructor = other.NamedArray;
        \\    var namedResult = named.map(identity);
        \\    assert.sameValue(namedGets, 1);
        \\    assert.sameValue(Object.getPrototypeOf(namedResult), Species.prototype);
        \\    assert.sameValue(namedResult.length, 2);
        \\
        \\    var foreignIntrinsicGets = 0;
        \\    Object.defineProperty(other.Array, Symbol.species, {
        \\        configurable: true,
        \\        get: function () { foreignIntrinsicGets++; return Species; }
        \\    });
        \\    var foreignIntrinsic = [3];
        \\    foreignIntrinsic.constructor = other.Array;
        \\    var foreignIntrinsicResult = foreignIntrinsic.map(identity);
        \\    assert.sameValue(foreignIntrinsicGets, 0);
        \\    assert.sameValue(Object.getPrototypeOf(foreignIntrinsicResult), Array.prototype);
        \\
        \\    var proxyGets = [];
        \\    var foreignArrayProxy = new Proxy(other.Array, {
        \\        get: function (target, key, receiver) {
        \\            proxyGets.push(key === Symbol.species ? "species" : String(key));
        \\            if (key === Symbol.species) return Species;
        \\            return Reflect.get(target, key, receiver);
        \\        }
        \\    });
        \\    var proxied = [4];
        \\    proxied.constructor = foreignArrayProxy;
        \\    var proxiedResult = proxied.map(identity);
        \\    assert.sameValue(proxyGets.join(","), "species");
        \\    assert.sameValue(Object.getPrototypeOf(proxiedResult), Species.prototype);
        \\
        \\    var boundGets = 0;
        \\    var foreignArrayBound = other.Array.bind(null);
        \\    Object.defineProperty(foreignArrayBound, Symbol.species, {
        \\        configurable: true,
        \\        get: function () { boundGets++; return Species; }
        \\    });
        \\    var bounded = [5];
        \\    bounded.constructor = foreignArrayBound;
        \\    var boundedResult = bounded.map(identity);
        \\    assert.sameValue(boundGets, 1);
        \\    assert.sameValue(Object.getPrototypeOf(boundedResult), Species.prototype);
        \\
        \\    var revoked = Proxy.revocable(other.Array, {});
        \\    var revokedInput = [6];
        \\    revokedInput.constructor = revoked.proxy;
        \\    revoked.revoke();
        \\    assert.throws(TypeError, function () { revokedInput.map(identity); });
        \\
        \\    var activeGets = 0;
        \\    var activeHolder = {};
        \\    Object.defineProperty(activeHolder, Symbol.species, {
        \\        get: function () { activeGets++; return Array; }
        \\    });
        \\    var active = [7];
        \\    active.constructor = activeHolder;
        \\    var activeResult = active.map(identity);
        \\    assert.sameValue(activeGets, 1);
        \\    assert.sameValue(Object.getPrototypeOf(activeResult), Array.prototype);
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Array species does not confuse a foreign native named Array with the intrinsic" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    _ = try js.eval(
        \\globalThis.__arraySpeciesRealmHandle = $262.createRealm();
        \\globalThis.__arraySpeciesForeignGlobal = __arraySpeciesRealmHandle.global;
        \\globalThis.__arraySpeciesResultCtor = function Species(length) { this.length = length; };
    );

    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    const foreign_global_atom = try js.runtime.internAtom("__arraySpeciesForeignGlobal");
    const foreign_global_value = try global.getProperty(foreign_global_atom);
    const foreign_global = try core.Object.expect(foreign_global_value);
    const foreign_realm = js.runtime.contexts.forGlobal(foreign_global, .include_constructing) orelse return error.TestUnexpectedResult;

    // Before the identity fix this ordinary C_FUNCTION was suppressed solely
    // because its internal dispatch name happened to be "Array". It owns the
    // foreign FunctionRealm, but it is not that realm's intrinsic %Array%.
    const fake_array = try core.function.nativeFunction(foreign_realm, "Array", 1);
    const fake_array_object = try core.Object.expect(fake_array);
    const species_ctor_atom = try js.runtime.internAtom("__arraySpeciesResultCtor");
    const species_ctor = try global.getProperty(species_ctor_atom);
    const species_atom = core.atom.predefinedId("Symbol.species", .symbol) orelse return error.TestUnexpectedResult;
    try fake_array_object.defineOwnProperty(js.runtime, species_atom, core.Descriptor.data(species_ctor, .method));

    const fake_array_atom = try js.runtime.internAtom("__arraySpeciesNamedNative");
    try global.defineOwnProperty(js.runtime, fake_array_atom, core.Descriptor.data(fake_array, .method));

    const result = try js.eval(
        \\var input = [1, 2];
        \\input.constructor = __arraySpeciesNamedNative;
        \\var output = input.map(function (value) { return value; });
        \\assert.sameValue(Object.getPrototypeOf(output), __arraySpeciesResultCtor.prototype);
        \\assert.sameValue(output.length, 2);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "TypedArray iterator methods accept cross-realm typed array receivers" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function () {
        \\    var other = $262.createRealm().global;
        \\    var local = new Uint8Array([42, 36]);
        \\    var remote = new other.Uint8Array([42, 36]);
        \\    assert.sameValue([...Uint8Array.prototype.values.call(remote)].toString(), "42,36");
        \\    assert.sameValue([...other.Uint8Array.prototype.values.call(local)].toString(), "42,36");
        \\    assert.sameValue([...Uint8Array.prototype.keys.call(remote)].toString(), "0,1");
        \\    assert.sameValue([...other.Uint8Array.prototype.entries.call(local)].toString(), "0,42,1,36");
        \\})();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "TypedArray iterator methods reject proxy-wrapped shared typed array receivers" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\(function (global) {
        \\    const {Object, Reflect, SharedArrayBuffer, WeakMap} = global;
        \\    const {apply: Reflect_apply, construct: Reflect_construct} = Reflect;
        \\    const {get: WeakMap_prototype_get, has: WeakMap_prototype_has} = WeakMap.prototype;
        \\    const sharedConstructors = new WeakMap();
        \\    function sharedConstructor(baseConstructor) {
        \\        class SharedTypedArray extends Object.getPrototypeOf(baseConstructor) {
        \\            constructor(...args) {
        \\                var array = Reflect_construct(baseConstructor, args);
        \\                var {buffer, byteOffset, length} = array;
        \\                var sharedBuffer = new SharedArrayBuffer(buffer.byteLength);
        \\                var sharedArray = Reflect_construct(baseConstructor, [sharedBuffer, byteOffset, length], new.target);
        \\                for (var i = 0; i < length; i++) sharedArray[i] = array[i];
        \\                return sharedArray;
        \\            }
        \\        }
        \\        sharedConstructors.set(SharedTypedArray, baseConstructor);
        \\        return SharedTypedArray;
        \\    }
        \\    function isSharedConstructor(constructor) {
        \\        return Reflect_apply(WeakMap_prototype_has, sharedConstructors, [constructor]);
        \\    }
        \\    var constructors = [Uint8Array];
        \\    if (typeof SharedArrayBuffer === "function") constructors.push(sharedConstructor(Uint8Array));
        \\    for (var constructor of constructors) {
        \\        if (isSharedConstructor(constructor)) {
        \\            assert.sameValue(Reflect_apply(WeakMap_prototype_get, sharedConstructors, [constructor]), Uint8Array);
        \\        }
        \\        var invalidReceiver = new Proxy(new constructor(), {});
        \\        assert.throws(TypeError, function () {
        \\            constructor.prototype.values.call(invalidReceiver);
        \\        });
        \\    }
        \\})(this);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "TypedArray array-like construction does not replay coercions after fast path bailout" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var calls = 0;
        \\var value = {
        \\  valueOf: function() {
        \\    calls++;
        \\    return 7;
        \\  }
        \\};
        \\var source = {};
        \\source.length = 2;
        \\source[0] = value;
        \\source.x = 1;
        \\source[1] = 8;
        \\var typed = new Int8Array(source);
        \\assert.sameValue(calls, 1);
        \\assert.sameValue(typed[0], 7);
        \\assert.sameValue(typed[1], 8);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "TypedArray defineProperty value conversion may detach buffer" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var ta = new Int8Array([17]);
        \\assert.sameValue(Reflect.defineProperty(ta, 0, {
        \\    value: {
        \\        valueOf: function() {
        \\            ta.buffer.transfer();
        \\            return 42;
        \\        }
        \\    }
        \\}), true);
        \\assert.sameValue(ta[0], undefined);
        \\
        \\var big = new BigInt64Array([17n]);
        \\assert.sameValue(Reflect.defineProperty(big, 0, {
        \\    value: {
        \\        valueOf: function() {
        \\            big.buffer.transfer();
        \\            return 42n;
        \\        }
        \\    }
        \\}), true);
        \\assert.sameValue(big[0], undefined);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "TypedArray and species accessors follow inherited QuickJS shape" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var typedDesc = Object.getOwnPropertyDescriptor(TypedArray, Symbol.species);
        \\assert.sameValue(typedDesc.set, undefined);
        \\assert.sameValue(typeof typedDesc.get, "function");
        \\assert.sameValue(typedDesc.enumerable, false);
        \\assert.sameValue(typedDesc.configurable, true);
        \\assert.sameValue(typedDesc.get.length, 0);
        \\assert.sameValue(typedDesc.get.name, "get [Symbol.species]");
        \\assert.sameValue(Object.hasOwn(typedDesc.get, "call"), false);
        \\assert.sameValue(typedDesc.get.call(Uint8Array), Uint8Array);
        \\assert.sameValue(Object.hasOwn(Uint8Array, Symbol.species), false);
        \\assert.sameValue(Object.hasOwn(Float16Array, Symbol.species), false);
        \\assert.sameValue(Uint8Array[Symbol.species], Uint8Array);
        \\assert.sameValue(Float16Array[Symbol.species], Float16Array);
        \\var arrayGetter = Object.getOwnPropertyDescriptor(Array, Symbol.species).get;
        \\assert.sameValue(Object.hasOwn(arrayGetter, "call"), false);
        \\assert.sameValue(arrayGetter.call(Array), Array);
        \\for (var C of [Promise, Map, Set]) {
        \\    var getter = Object.getOwnPropertyDescriptor(C, Symbol.species).get;
        \\    assert.sameValue(Object.hasOwn(getter, "call"), false);
        \\    assert.sameValue(getter.call(C), C);
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Date/Function prototype auto-init install preserves toPrimitive and hasInstance descriptors" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var dateDesc = Object.getOwnPropertyDescriptor(Date.prototype, Symbol.toPrimitive);
        \\assert.sameValue(typeof dateDesc.value, "function");
        \\assert.sameValue(dateDesc.value.length, 1);
        \\assert.sameValue(dateDesc.writable, false);
        \\assert.sameValue(dateDesc.enumerable, false);
        \\assert.sameValue(dateDesc.configurable, true);
        \\assert.sameValue((new Date(0))[Symbol.toPrimitive]("number"), 0);
        \\
        \\var hasInstanceDesc = Object.getOwnPropertyDescriptor(Function.prototype, Symbol.hasInstance);
        \\assert.sameValue(typeof hasInstanceDesc.value, "function");
        \\assert.sameValue(hasInstanceDesc.value.length, 1);
        \\assert.sameValue(hasInstanceDesc.writable, false);
        \\assert.sameValue(hasInstanceDesc.enumerable, false);
        \\assert.sameValue(hasInstanceDesc.configurable, false);
        \\function C() {}
        \\assert.sameValue(new C() instanceof C, true);
        \\assert.sameValue(1 instanceof C, false);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Lazy standard native accessors preserve descriptors and receiver markers" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var symbolDesc = Object.getOwnPropertyDescriptor(Symbol.prototype, "description");
        \\assert.sameValue(typeof symbolDesc.get, "function");
        \\assert.sameValue(symbolDesc.get.name, "get description");
        \\assert.sameValue(symbolDesc.get.length, 0);
        \\assert.sameValue(symbolDesc.set, undefined);
        \\assert.sameValue(symbolDesc.enumerable, false);
        \\assert.sameValue(symbolDesc.configurable, true);
        \\assert.sameValue(symbolDesc.get.call(Symbol("lazy-symbol")), "lazy-symbol");
        \\
        \\var mapSizeDesc = Object.getOwnPropertyDescriptor(Map.prototype, "size");
        \\assert.sameValue(typeof mapSizeDesc.get, "function");
        \\assert.sameValue(mapSizeDesc.get.name, "get size");
        \\assert.sameValue(mapSizeDesc.get.length, 0);
        \\assert.sameValue(mapSizeDesc.set, undefined);
        \\assert.sameValue(mapSizeDesc.get.call(new Map([["k", 1]])), 1);
        \\assert.throws(TypeError, function() { mapSizeDesc.get.call(new Set([1])); });
        \\
        \\var setSizeDesc = Object.getOwnPropertyDescriptor(Set.prototype, "size");
        \\assert.sameValue(typeof setSizeDesc.get, "function");
        \\assert.sameValue(setSizeDesc.get.name, "get size");
        \\assert.sameValue(setSizeDesc.get.length, 0);
        \\assert.sameValue(setSizeDesc.set, undefined);
        \\assert.sameValue(setSizeDesc.get.call(new Set([1, 2])), 2);
        \\assert.throws(TypeError, function() { setSizeDesc.get.call(new Map()); });
        \\
        \\var disposedDesc = Object.getOwnPropertyDescriptor(DisposableStack.prototype, "disposed");
        \\assert.sameValue(typeof disposedDesc.get, "function");
        \\assert.sameValue(disposedDesc.get.name, "get disposed");
        \\assert.sameValue(disposedDesc.get.length, 0);
        \\assert.sameValue(disposedDesc.set, undefined);
        \\assert.sameValue(disposedDesc.get.call(new DisposableStack()), false);
        \\assert.throws(TypeError, function() { disposedDesc.get.call({}); });
        \\
        \\var asyncDisposedDesc = Object.getOwnPropertyDescriptor(AsyncDisposableStack.prototype, "disposed");
        \\assert.sameValue(typeof asyncDisposedDesc.get, "function");
        \\assert.sameValue(asyncDisposedDesc.get.name, "get disposed");
        \\assert.sameValue(asyncDisposedDesc.get.length, 0);
        \\assert.sameValue(asyncDisposedDesc.set, undefined);
        \\assert.sameValue(asyncDisposedDesc.get.call(new AsyncDisposableStack()), false);
        \\assert.throws(TypeError, function() { asyncDisposedDesc.get.call({}); });
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "typed array instances keep concrete class identity" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var int32 = new Int32Array(new ArrayBuffer(16));
        \\assert.sameValue(Object.getPrototypeOf(int32), Int32Array.prototype);
        \\assert.sameValue(Object.prototype.toString.call(int32), "[object Int32Array]");
        \\var uint8 = new Uint8Array(4);
        \\assert.sameValue(Object.getPrototypeOf(uint8), Uint8Array.prototype);
        \\assert.sameValue(Object.prototype.toString.call(uint8), "[object Uint8Array]");
        \\var float64 = new Float64Array([1, 2]);
        \\assert.sameValue(Object.getPrototypeOf(float64), Float64Array.prototype);
        \\assert.sameValue(Object.prototype.toString.call(float64), "[object Float64Array]");
        \\var big = new BigUint64Array([1n]);
        \\assert.sameValue(Object.getPrototypeOf(big), BigUint64Array.prototype);
        \\assert.sameValue(Object.prototype.toString.call(big), "[object BigUint64Array]");
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "RegExp lazy native accessors preserve descriptor and mutation semantics" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var sourceDesc = Object.getOwnPropertyDescriptor(RegExp.prototype, "source");
        \\assert.sameValue(typeof sourceDesc.get, "function");
        \\assert.sameValue(sourceDesc.get.name, "get source");
        \\assert.sameValue(sourceDesc.get.length, 0);
        \\assert.sameValue(sourceDesc.set, undefined);
        \\assert.sameValue(sourceDesc.enumerable, false);
        \\assert.sameValue(sourceDesc.configurable, true);
        \\assert.sameValue(sourceDesc.get.call(/ab+c/i), "ab+c");
        \\assert.sameValue(/ab+c/i.source, "ab+c");
        \\assert.sameValue(/ab+c/i.flags, "i");
        \\
        \\var speciesDesc = Object.getOwnPropertyDescriptor(RegExp, Symbol.species);
        \\assert.sameValue(typeof speciesDesc.get, "function");
        \\assert.sameValue(speciesDesc.get.name, "get [Symbol.species]");
        \\assert.sameValue(speciesDesc.get.length, 0);
        \\assert.sameValue(speciesDesc.set, undefined);
        \\assert.sameValue(speciesDesc.get.call(RegExp), RegExp);
        \\
        \\(function() {
        \\  "use strict";
        \\  var threw = false;
        \\  try { RegExp.prototype.unicodeSets = 1; } catch (e) { threw = e instanceof TypeError; }
        \\  assert.sameValue(threw, true);
        \\})();
        \\var unicodeSetsDesc = Object.getOwnPropertyDescriptor(RegExp.prototype, "unicodeSets");
        \\assert.sameValue(typeof unicodeSetsDesc.get, "function");
        \\assert.sameValue(unicodeSetsDesc.set, undefined);
        \\
        \\Object.defineProperty(RegExp.prototype, "dotAll", {});
        \\var dotAllDesc = Object.getOwnPropertyDescriptor(RegExp.prototype, "dotAll");
        \\assert.sameValue(typeof dotAllDesc.get, "function");
        \\assert.sameValue(dotAllDesc.set, undefined);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "getter-only builtins materialize an accessor once in their defining realm" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval("globalThis.viewChild = Object.create(DataView.prototype);");
    const global = try zjs.exec.zjs_vm.contextGlobal(js.context);
    const child = try core.Object.expect(try global.getProperty(try js.runtime.internAtom("viewChild")));
    const proto = child.getPrototype().?;
    const length = core.atom.predefinedId("byteLength", .string).?;
    const offset = core.atom.predefinedId("byteOffset", .string).?;
    const buffer = core.atom.predefinedId("buffer", .string).?;
    try std.testing.expect(proto.isAutoInitAt(proto.findProperty(length).?));
    try std.testing.expectError(error.AccessorWithoutSetter, child.setProperty(js.runtime, length, core.JSValue.undefinedValue()));
    try std.testing.expect(child.findProperty(length) == null);
    try std.testing.expect(proto.isAutoInitAt(proto.findProperty(length).?));
    try std.testing.expectError(error.AccessorWithoutSetter, proto.setProperty(js.runtime, offset, core.JSValue.undefinedValue()));
    try std.testing.expect(proto.isAutoInitAt(proto.findProperty(buffer).?));
    try std.testing.expect(try zjs.exec.object_ops.ownDataOrAutoInitPropertyValue(proto, buffer) == null);
    _ = try js.eval(
        \\const view = new DataView(new ArrayBuffer(8), 2, 5);
        \\assert.sameValue(view.byteLength, 5);
        \\const p = DataView.prototype;
        \\const d = Object.getOwnPropertyDescriptor(p, "byteOffset");
        \\assert.sameValue(d.get.call(view), 2);
        \\assert.sameValue(d.get, Object.getOwnPropertyDescriptor(p, "byteOffset").get);
        \\assert.sameValue(d.set, undefined);
        \\assert.sameValue(d.get.name, "get byteOffset");
        \\assert.sameValue(Reflect.set(viewChild, "buffer", null), false);
        \\assert.sameValue(Object.hasOwn(viewChild, "buffer"), false);
        \\assert.sameValue(Reflect.deleteProperty(RegExp, "$9"), true);
        \\Object.defineProperty(RegExp, "$8", { value: 8 });
        \\assert.sameValue(RegExp.$8, 8);
        \\Object.freeze(RegExp);
        \\const cap = Object.getOwnPropertyDescriptor(RegExp, "$7");
        \\assert.sameValue(cap.get.name, "get $7");
        \\assert.sameValue(cap.configurable, false);
    );
    try std.testing.expectEqual(core.property.Kind.accessor, proto.propKindAt(proto.findProperty(length).?));
}

test "Buffer and TypedArray lazy native accessors preserve descriptor semantics" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var buffer = new ArrayBuffer(8);
        \\var byteLengthDesc = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, "byteLength");
        \\assert.sameValue(typeof byteLengthDesc.get, "function");
        \\assert.sameValue(byteLengthDesc.get.name, "get byteLength");
        \\assert.sameValue(byteLengthDesc.get.length, 0);
        \\assert.sameValue(byteLengthDesc.set, undefined);
        \\assert.sameValue(byteLengthDesc.get.call(buffer), 8);
        \\assert.sameValue(buffer.byteLength, 8);
        \\
        \\var arrayBufferSpecies = Object.getOwnPropertyDescriptor(ArrayBuffer, Symbol.species);
        \\assert.sameValue(typeof arrayBufferSpecies.get, "function");
        \\assert.sameValue(arrayBufferSpecies.get.name, "get [Symbol.species]");
        \\assert.sameValue(arrayBufferSpecies.get.call(ArrayBuffer), ArrayBuffer);
        \\
        \\(function() {
        \\  "use strict";
        \\  var threw = false;
        \\  try { ArrayBuffer.prototype.resizable = 1; } catch (e) { threw = e instanceof TypeError; }
        \\  assert.sameValue(threw, true);
        \\})();
        \\
        \\var view = new DataView(buffer, 2, 4);
        \\var viewOffsetDesc = Object.getOwnPropertyDescriptor(DataView.prototype, "byteOffset");
        \\assert.sameValue(typeof viewOffsetDesc.get, "function");
        \\assert.sameValue(viewOffsetDesc.get.name, "get byteOffset");
        \\assert.sameValue(viewOffsetDesc.set, undefined);
        \\assert.sameValue(viewOffsetDesc.get.call(view), 2);
        \\
        \\var typed = new Uint8Array(buffer);
        \\var typedLengthDesc = Object.getOwnPropertyDescriptor(TypedArray.prototype, "length");
        \\assert.sameValue(typeof typedLengthDesc.get, "function");
        \\assert.sameValue(typedLengthDesc.get.name, "get length");
        \\assert.sameValue(typedLengthDesc.set, undefined);
        \\assert.sameValue(typedLengthDesc.get.call(typed), 8);
        \\var tagDesc = Object.getOwnPropertyDescriptor(TypedArray.prototype, Symbol.toStringTag);
        \\assert.sameValue(typeof tagDesc.get, "function");
        \\assert.sameValue(tagDesc.get.name, "get [Symbol.toStringTag]");
        \\assert.sameValue(tagDesc.set, undefined);
        \\assert.sameValue(tagDesc.get.call(typed), "Uint8Array");
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "standard constructors publish final prototype graphs and eager metadata" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function assertDataDescriptor(object, key, value, writable, enumerable, configurable) {
        \\    var descriptor = Object.getOwnPropertyDescriptor(object, key);
        \\    assert.sameValue(descriptor.value, value);
        \\    assert.sameValue(descriptor.writable, writable);
        \\    assert.sameValue(descriptor.enumerable, enumerable);
        \\    assert.sameValue(descriptor.configurable, configurable);
        \\}
        \\
        \\var constructors = [
        \\    [Object, "Object", 1, Function.prototype, null],
        \\    [Function, "Function", 1, Function.prototype, Object.prototype],
        \\    [Array, "Array", 1, Function.prototype, Object.prototype],
        \\    [Error, "Error", 1, Function.prototype, Object.prototype],
        \\    [TypeError, "TypeError", 1, Error, Error.prototype],
        \\    [DOMException, "DOMException", 0, Function.prototype, Error.prototype],
        \\    [Map, "Map", 0, Function.prototype, Object.prototype],
        \\    [Int8Array, "Int8Array", 3, TypedArray, TypedArray.prototype]
        \\];
        \\for (var entry of constructors) {
        \\    var constructor = entry[0];
        \\    assert.sameValue(Object.getPrototypeOf(constructor), entry[3]);
        \\    assert.sameValue(Object.getPrototypeOf(constructor.prototype), entry[4]);
        \\    assertDataDescriptor(constructor, "name", entry[1], false, false, true);
        \\    assertDataDescriptor(constructor, "length", entry[2], false, false, true);
        \\    assertDataDescriptor(constructor, "prototype", constructor.prototype, false, false, false);
        \\    assertDataDescriptor(constructor.prototype, "constructor", constructor, true, false, true);
        \\}
        \\assert.sameValue(typeof Function.prototype, "function");
        \\assert.sameValue(Function.prototype.name, "");
        \\assert.sameValue(Function.prototype.length, 0);
        \\assert.sameValue(Object.getPrototypeOf(Function.prototype), Object.prototype);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "an Error that never captured a stack reports an empty one wherever it is read" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    js.runtime.setMemoryLimit(2 * 1024 * 1024);
    defer js.runtime.setMemoryLimit(null);
    // The preallocated out-of-memory error cannot capture a stack; reading
    // `stack` used to rebuild one from the reader's frames each time.
    // One request above the limit raises it and leaves the heap free for
    // the checks. Filling the heap object by object left that room to
    // chance: when none remained, the script ended on a second, uncaught
    // out-of-memory error.
    _ = try js.eval(
        \\var oom;
        \\try { "x".repeat(8 * 1024 * 1024); } catch (error) { oom = error; }
        \\if (!(oom instanceof InternalError)) throw new Error("expected out of memory");
        \\function elsewhere() { return oom.stack; }
        \\if (oom.stack !== "" || elsewhere() !== "") throw new Error("stack: " + oom.stack);
    );
    try std.testing.expect(!js.context.hasException());
}

test "host atob/btoa errors stay Error-like when the global DOMException is gone" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval(
        \\var D = DOMException, e;
        \\delete globalThis.DOMException;
        \\try { atob("*"); } catch (error) { e = error; }
        \\assert.sameValue(Object.getPrototypeOf(e), Error.prototype);
        \\assert.sameValue(String(e), "InvalidCharacterError: The string to be decoded is not correctly encoded");
        \\assert.sameValue(e.code, 5);
        \\globalThis.DOMException = 1;
        \\try { btoa("\\u0100"); } catch (error) { e = error; }
        \\assert.sameValue(Object.getPrototypeOf(e), Error.prototype);
        \\globalThis.DOMException = D;
        \\try { atob("*"); } catch (error) { e = error; }
        \\assert(e instanceof D);
    );
    try std.testing.expect(!js.context.hasException());
}

test "Annex B: a block function named arguments in a sloppy arrow binds the arrow's arguments" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();
    _ = try js.eval(
        \\var f = () => { var before = typeof arguments; { function arguments() {} } return before + " " + typeof arguments; };
        \\assert.sameValue(f(), "undefined function");
        \\function outer() { return (() => { { function arguments() {} } return typeof arguments; })(); }
        \\assert.sameValue(outer(1), "function");
        \\// A function with an arguments object keeps it (B.3.2.1: "arguments" is in parameterNames).
        \\function plain() { { function arguments() {} } return typeof arguments; }
        \\assert.sameValue(plain(), "object");
    );
    try std.testing.expect(!js.context.hasException());
}

test "host DOMException materializes once with the original Error prototype" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval("var originalErrorPrototype = Error.prototype; globalThis.Error = null;");
    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    const slot = global.findProperty(core.atom.ids.DOMException).?;
    try std.testing.expect(global.isAutoInitAt(slot));
    _ = try js.eval(
        \\var dom = Object.getOwnPropertyDescriptor(globalThis, "DOMException");
        \\assert.sameValue(dom.value, DOMException);
        \\assert.sameValue(dom.writable, true);
        \\assert.sameValue(dom.enumerable, false);
        \\assert.sameValue(dom.configurable, true);
        \\assert.sameValue(Object.getPrototypeOf(dom.value.prototype), originalErrorPrototype);
        \\assert.sameValue(new dom.value("x", "AbortError").code, 20);
    );
}

test "host DOMException installation redefines an existing configurable property" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    try global.defineOwnProperty(js.runtime, core.atom.ids.DOMException, core.Descriptor.data(core.JSValue.int32(1), .{ .configurable = true }));
    _ = try js.eval(
        \\const d = Object.getOwnPropertyDescriptor(globalThis, "DOMException");
        \\assert.sameValue(typeof d.value, "function");
        \\assert.sameValue(d.value, DOMException);
        \\assert.sameValue(d.writable, true);
        \\assert.sameValue(d.enumerable, false);
        \\assert.sameValue(d.configurable, true);
        \\assert.sameValue(new DOMException("", "DataCloneError").code, 25);
    );
}

test "host DOMException keeps WebIDL construction, codes, and subclassing" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\assert.sameValue(DOMException.INDEX_SIZE_ERR, 1);
        \\assert.sameValue(DOMException.prototype.DATA_CLONE_ERR, 25);
        \\assert.sameValue(Object.getOwnPropertyDescriptor(DOMException, "ABORT_ERR").enumerable, true);
        \\assert.sameValue(Object.prototype.toString.call(DOMException.prototype), "[object DOMException]");
        \\var found = new DOMException("gone", "NotFoundError");
        \\assert.sameValue(found.name, "NotFoundError");
        \\assert.sameValue(found.message, "gone");
        \\assert.sameValue(found.code, 8);
        \\assert(found instanceof DOMException && found instanceof Error);
        \\assert(Error.isError(found));
        \\var plain = new DOMException();
        \\assert.sameValue(plain.name + ":" + plain.message + ":" + plain.code, "Error::0");
        \\class Abort extends DOMException { constructor() { super("stop", "AbortError"); } }
        \\var aborted = new Abort();
        \\assert.sameValue(Object.getPrototypeOf(aborted), Abort.prototype);
        \\assert.sameValue(aborted.code, 20);
        \\assert.throws(TypeError, function () { DOMException("no new"); });
        \\var decodeError;
        \\try { atob("*"); } catch (error) { decodeError = error; }
        \\assert(decodeError instanceof DOMException);
        \\assert.sameValue(decodeError.name, "InvalidCharacterError");
        \\assert.sameValue(decodeError.code, 5);
        \\function makeException() { return new DOMException("where"); }
        \\function throwFromAtob() { atob("*"); }
        \\assert(makeException().stack.includes("makeException"), "stack is captured at construction");
        \\try { throwFromAtob(); } catch (error) { decodeError = error; }
        \\assert(decodeError.stack.includes("throwFromAtob"), "host-thrown stack names the caller");
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "host navigator and performance keep their shapes" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var navigatorSlot = Object.getOwnPropertyDescriptor(globalThis, "navigator");
        \\assert.sameValue(navigatorSlot.enumerable && navigatorSlot.configurable && !navigatorSlot.writable, true);
        \\assert.sameValue(navigator.userAgent, "quickjs-ng/0.14.0");
        \\assert.sameValue(Object.prototype.toString.call(navigator), "[object Navigator]");
        \\var agent = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(navigator), "userAgent");
        \\assert.sameValue(typeof agent.get + ":" + agent.enumerable, "function:true");
        \\var performanceSlot = Object.getOwnPropertyDescriptor(globalThis, "performance");
        \\assert.sameValue(!performanceSlot.enumerable && performanceSlot.writable && performanceSlot.configurable, true);
        \\var first = performance.now();
        \\var second = performance.now();
        \\assert(first >= 0 && second >= first);
        \\assert.sameValue(typeof performance.timeOrigin, "number");
        \\assert(Math.abs(performance.timeOrigin + performance.now() - Date.now()) < 1000, "timeOrigin is epoch time");
        \\assert.sameValue(Object.getOwnPropertyDescriptor(performance, "timeOrigin").writable, false);
    );
    try std.testing.expect(result.is(.undefined_value));
}

test "Function and Reflect apply preserve target classes and argument shapes" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function signature() {
        \\    return arguments.length + ":" + arguments[0] + ":"
        \\        + arguments[arguments.length - 1];
        \\}
        \\var counts = [0, 1, 8, 9, 16, 64];
        \\for (var countIndex = 0; countIndex < counts.length; countIndex++) {
        \\    var count = counts[countIndex];
        \\    var dense = Array(count);
        \\    for (var index = 0; index < count; index++) dense[index] = index + 1;
        \\    var expected = count === 0
        \\        ? "0:undefined:undefined"
        \\        : count + ":1:" + count;
        \\    assert.sameValue(signature.apply(null, dense), expected);
        \\    assert.sameValue(Reflect.apply(signature, null, dense), expected);
        \\}
        \\assert.sameValue(signature.apply(null), "0:undefined:undefined");
        \\assert.sameValue(signature.apply(null, null), "0:undefined:undefined");
        \\assert.sameValue(signature.apply(null, undefined), "0:undefined:undefined");
        \\assert.sameValue(Reflect.apply(signature, null, []), "0:undefined:undefined");
        \\
        \\function sloppyThis() { return this === globalThis; }
        \\function strictThis() { "use strict"; return this; }
        \\assert.sameValue(sloppyThis.apply(null, []), true);
        \\assert.sameValue(strictThis.apply(null, []), null);
        \\var arrowOwner = {
        \\    make: function() { return () => this; }
        \\};
        \\var lexicalArrow = arrowOwner.make();
        \\assert.sameValue(lexicalArrow.apply({ ignored: true }, []), arrowOwner);
        \\function closureFactory(offset) {
        \\    return function(value) { return offset + value; };
        \\}
        \\assert.sameValue(closureFactory(40).apply(null, [2]), 42);
        \\
        \\assert.sameValue(Math.max.apply(null, [3, 9, 4]), 9);
        \\function boundTarget(left, right) {
        \\    return this.base + left + right;
        \\}
        \\var bound = boundTarget.bind({ base: 10 }, 20);
        \\assert.sameValue(bound.apply({ base: 1000 }, [12]), 42);
        \\var trapOrder = [];
        \\var proxied = new Proxy(boundTarget, {
        \\    apply: function(target, receiver, list) {
        \\        trapOrder.push(receiver.base, list.length, list[0], list[1]);
        \\        return Reflect.apply(target, receiver, list);
        \\    }
        \\});
        \\assert.sameValue(proxied.apply({ base: 30 }, [5, 7]), 42);
        \\assert.sameValue(trapOrder.join(","), "30,2,5,7");
        \\class ApplyClass {}
        \\assert.throws(TypeError, function() { ApplyClass.apply(null, []); });
        \\
        \\var other = $262.createRealm().global;
        \\var foreign = other.eval(
        \\    "(function foreign(value) { return this.base + value; })"
        \\);
        \\assert.sameValue(foreign.apply({ base: 40 }, [2]), 42);
        \\async function asyncTarget(value) { return value + 1; }
        \\var asyncResult = asyncTarget.apply(null, [41]);
        \\assert.sameValue(asyncResult instanceof Promise, true);
        \\function* generatorTarget(value) { yield value + 1; }
        \\var generatorResult = generatorTarget.apply(null, [41]);
        \\assert.sameValue(generatorResult.next().value, 42);
        \\
        \\function helper(value) { return value + 1; }
        \\function callbackToHelper(value) { return helper(value); }
        \\assert.sameValue(callbackToHelper.apply(null, [41]), 42);
        \\function reentrantApply(value) {
        \\    if (value === 0) return 40;
        \\    return reentrantApply.apply(null, [value - 1]) + 1;
        \\}
        \\assert.sameValue(reentrantApply.apply(null, [2]), 42);
        \\assert.sameValue(
        \\    (function() { return signature.apply(null, arguments); })(1, 2, 3),
        \\    "3:1:3"
        \\);
        \\
        \\var genericOrder = [];
        \\var generic = {
        \\    get length() {
        \\        genericOrder.push("length");
        \\        return 2;
        \\    },
        \\    get 0() {
        \\        genericOrder.push("0");
        \\        this.extra = 99;
        \\        return 20;
        \\    },
        \\    get 1() {
        \\        genericOrder.push("1");
        \\        return 22;
        \\    },
        \\    get 2() {
        \\        genericOrder.push("2");
        \\        return this.extra;
        \\    }
        \\};
        \\assert.sameValue(
        \\    Reflect.apply(function(a, b) { return a + b; }, null, generic),
        \\    42
        \\);
        \\assert.sameValue(genericOrder.join(","), "length,0,1");
        \\
        \\globalThis.__nativeApplyIndirect = 0;
        \\function indirectApplyProbe() {
        \\    var hiddenFromIndirectEval = 1;
        \\    return (0, eval).apply(null, [
        \\        "globalThis.__nativeApplyIndirect = 42; typeof hiddenFromIndirectEval;"
        \\    ]);
        \\}
        \\assert.sameValue(indirectApplyProbe(), "undefined");
        \\assert.sameValue(globalThis.__nativeApplyIndirect, 42);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Promise.finally callbacks keep internal state off user properties" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    var output_buffer: [64]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    const result = try js.evalWithOutput(
        \\var savedFulfill;
        \\var savedReject;
        \\var cleanupCount = 0;
        \\var p = new Promise(function() {});
        \\p.then = function(onFulfilled, onRejected) {
        \\    savedFulfill = onFulfilled;
        \\    savedReject = onRejected;
        \\    return Promise.prototype.then.call(this, onFulfilled, onRejected);
        \\};
        \\p.finally(function() {
        \\    cleanupCount += 1;
        \\    print("cleanup", cleanupCount);
        \\    return "cleanup-result";
        \\});
        \\assert.sameValue("__zjs_promise_finally_mode" in savedFulfill, false);
        \\assert.sameValue("__zjs_promise_finally_callback" in savedFulfill, false);
        \\assert.sameValue("__zjs_promise_finally_constructor" in savedFulfill, false);
        \\assert.sameValue("__zjs_promise_finally_mode" in savedReject, false);
        \\assert.sameValue(Object.getOwnPropertyDescriptor(savedFulfill, "__zjs_promise_finally_mode"), undefined);
        \\assert.sameValue(savedFulfill.__zjs_promise_finally_mode, undefined);
        \\savedFulfill.__zjs_promise_finally_callback = function() {
        \\    print("tampered");
        \\    return "bad";
        \\};
        \\savedFulfill.__zjs_promise_finally_payload = "bad";
        \\savedFulfill("direct");
        \\print("after direct");
    , &stream);

    try std.testing.expect(result.is(.undefined_value));
    try std.testing.expectEqualStrings("cleanup 1\nafter direct\n", stream.buffered());
    try std.testing.expect(!js.context.hasException());
}

test "Object constructor record preserves call and construct semantics" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\const value = { marker: 1 };
        \\assert.sameValue(Object.prototype.hasOwnProperty("Object"), false);
        \\assert.sameValue(Object(value), value);
        \\assert.sameValue(Object.call(null, value), value);
        \\assert.sameValue(Object(value, 2, 3), value);
        \\assert.sameValue(Object() instanceof Object, true);
        \\assert.sameValue(Object(null) instanceof Object, true);
        \\assert.sameValue(Object(undefined) instanceof Object, true);
        \\assert.sameValue(Object(7).valueOf(), 7);
        \\assert.sameValue(Object(true).valueOf(), true);
        \\assert.sameValue(Object("z").valueOf(), "z");
        \\assert.sameValue(Object(1n).valueOf(), 1n);
        \\const symbol = Symbol("s");
        \\assert.sameValue(Object(symbol).valueOf(), symbol);
        \\const renamed = Object;
        \\const originalName = Object.getOwnPropertyDescriptor(renamed, "name");
        \\Object.defineProperty(renamed, "name", { value: "RenamedObject" });
        \\assert.sameValue(renamed(value), value);
        \\assert.sameValue(new renamed(value), value);
        \\function NewTarget() {}
        \\const reflected = Reflect.construct(renamed, [value], NewTarget);
        \\assert.sameValue(reflected === value, false);
        \\assert.sameValue(Object.getPrototypeOf(reflected), NewTarget.prototype);
        \\class ObjectSubclass extends renamed {}
        \\const subclassed = new ObjectSubclass(value);
        \\assert.sameValue(subclassed === value, false);
        \\assert.sameValue(Object.getPrototypeOf(subclassed), ObjectSubclass.prototype);
        \\Object.defineProperty(renamed, "name", originalName);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "property compaction preserves enumeration order across interleaved deletes" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\const object = {};
        \\for (let i = 0; i < 16; i++) object["p" + i] = i * 10;
        \\for (let i = 0; i < 16; i += 2) delete object["p" + i];
        \\assert.sameValue(Object.keys(object).join(","), "p1,p3,p5,p7,p9,p11,p13,p15");
        \\assert.sameValue(Object.keys(object).map(k => object[k]).join(","), "10,30,50,70,90,110,130,150");
        \\for (let i = 16; i < 24; i++) object["p" + i] = i * 10;
        \\for (let i = 1; i < 16; i += 2) delete object["p" + i];
        \\assert.sameValue(Object.keys(object).join(","), "p16,p17,p18,p19,p20,p21,p22,p23");
        \\object.p3 = 303;
        \\assert.sameValue(Object.keys(object).join(","), "p16,p17,p18,p19,p20,p21,p22,p23,p3");
        \\assert.sameValue(Object.keys(object).map(k => k + ":" + object[k]).join("|"), "p16:160|p17:170|p18:180|p19:190|p20:200|p21:210|p22:220|p23:230|p3:303");
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "shared engine baseline restore survives compacting global deletes" {
    const js = helpers.sharedTestEngine();

    _ = try js.eval(
        \\const root = globalThis;
        \\const names = Object.getOwnPropertyNames(root);
        \\const descriptor = Object.getOwnPropertyDescriptor;
        \\for (const name of names) {
        \\    const current = descriptor(root, name);
        \\    if (current && current.configurable) delete root[name];
        \\}
    );
    try std.testing.expect(js.context.global.?.shape_ref.deletedPropCount() < 8);

    helpers.endSharedTest();
    defer helpers.endSharedTest();
    const check = try js.eval(
        \\assert.sameValue(typeof Object, "function");
        \\assert.sameValue(typeof Array, "function");
        \\assert.sameValue(typeof globalThis, "object");
        \\assert.sameValue(typeof print, "function");
        \\assert.sameValue(eval("1 + 1"), 2);
    );
    try std.testing.expect(check.is(.undefined_value));
}

test "native cproto distinguishes construct-only and callable constructors" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\assert.throws(TypeError, function() { Map(); });
        \\assert.throws(TypeError, function() { Set(); });
        \\assert.throws(TypeError, function() { WeakMap(); });
        \\assert.throws(TypeError, function() { WeakSet(); });
        \\assert.sameValue(Array(1).length, 1);
        \\assert.sameValue(String(1), "1");
        \\assert.sameValue(RegExp("x").source, "x");
        \\assert.sameValue(typeof Date(), "string");
        \\assert.sameValue(Object(null) instanceof Object, true);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "WeakMap and WeakSet accept non-registered symbols as weak keys" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\const key = Symbol("weak");
        \\const other = Symbol("weak");
        \\const map = new WeakMap([[key, 1]]);
        \\assert.sameValue(map.get(key), 1);
        \\assert.sameValue(map.has(other), false);
        \\assert.sameValue(map.set(other, 2), map);
        \\assert.sameValue(map.get(other), 2);
        \\assert.sameValue(map.delete(key), true);
        \\assert.sameValue(map.has(key), false);
        \\const set = new WeakSet([key]);
        \\assert.sameValue(set.has(key), true);
        \\assert.sameValue(set.add(other), set);
        \\assert.sameValue(set.has(other), true);
        \\assert.sameValue(set.delete(key), true);
        \\assert.sameValue(set.has(key), false);
        \\assert.throws(TypeError, function () { map.set(Symbol.for("registered"), 3); });
        \\assert.throws(TypeError, function () { set.add(Symbol.for("registered")); });
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "host WeakMap mutation closure rejects registered symbol keys" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const map_value = try engine.exec.collection_ops.constructBare(rt, 3);
    const map_object = objectFromValue(map_value);

    const registered_atom = try rt.atoms.internGlobalSymbol("registered");
    const registered_key = try rt.symbolValue(registered_atom);

    if (mutateHeldCollectionThenThrow(rt, map_value, registered_key)) |_| {
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.TypeError, err);
    }
    try std.testing.expectEqual(@as(usize, 0), map_object.weakCollectionEntries().len);
}

test "host WeakMap mutation closure links entries into existing weak index" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const map_value = try engine.exec.collection_ops.constructBare(rt, 3);
    const map_object = objectFromValue(map_value);

    var keys: [8]*core.Object = undefined;
    var key_count: usize = 0;
    defer {}

    for (&keys, 0..) |*slot, index| {
        const key = try core.Object.create(rt, core.class.ids.object, null);
        slot.* = key;
        key_count += 1;
        _ = try engine.exec.collection_ops.methodCall(rt, map_value, 1, &.{ key.value(), core.JSValue.int32(@intCast(index)) });
    }
    try std.testing.expectEqual(@as(usize, 8), map_object.weakCollectionEntries().len);
    try std.testing.expect(map_object.collectionBucketHeads().len != 0);

    const mutation_key = try core.Object.create(rt, core.class.ids.object, null);

    try std.testing.expectError(
        error.JSException,
        mutateHeldCollectionThenThrow(rt, map_value, mutation_key.value()),
    );

    try std.testing.expectEqual(@as(usize, 9), map_object.weakCollectionEntries().len);
    const get_result = try engine.exec.collection_ops.methodCall(rt, map_value, 2, &.{mutation_key.value()});
    try helpers.expectStringValueBytes(get_result, "mutated");
}

test "Map forEach mutation closure rewrites a held map then throws" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var map = new Map([[1, "a"], [2, "b"], [3, "c"]]);
        \\try {
        \\  map.forEach(function (value, key) {
        \\    if (key === 1) {
        \\      map.set(1, "mutated");
        \\      throw new TypeError("mutated");
        \\    }
        \\  });
        \\  throw new Test262Error("expected throw");
        \\} catch (error) {
        \\  assert.sameValue(error instanceof TypeError, true);
        \\  assert.sameValue(map.get(1), "mutated");
        \\  assert.sameValue(map.get(2), "b");
        \\  assert.sameValue(map.size, 3);
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Set combinator results use the realm intrinsic prototype after global mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var IntrinsicSet = Set;
        \\function checkSetCombinators() {
        \\  var left = new IntrinsicSet([1, 2]);
        \\  var right = new IntrinsicSet([2, 3]);
        \\  var results = [
        \\    [left.union(right), [1, 2, 3]],
        \\    [left.intersection(right), [2]],
        \\    [left.difference(right), [1]],
        \\    [left.symmetricDifference(right), [1, 3]]
        \\  ];
        \\  for (var i = 0; i < results.length; i++) {
        \\    assert.sameValue(Object.getPrototypeOf(results[i][0]), IntrinsicSet.prototype);
        \\    assert.compareArray([...results[i][0]], results[i][1]);
        \\  }
        \\}
        \\try {
        \\  globalThis.Set = function Polyfill() {};
        \\  checkSetCombinators();
        \\  delete globalThis.Set;
        \\  checkSetCombinators();
        \\} finally {
        \\  globalThis.Set = IntrinsicSet;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Map.groupBy rejects nullish items before checking the callback" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    var output_buffer: [256]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    _ = try js.evalWithOutput(
        \\function show(fn) { try { fn(); print("no throw"); } catch (e) { print(e.name + ":" + e.message); } }
        \\show(() => Map.groupBy(null, 1));
        \\show(() => Map.groupBy(undefined, () => 1));
        \\show(() => Map.groupBy());
        \\show(() => Map.groupBy([1], 1));
        \\show(() => Map.groupBy([1], undefined));
    , &stream);

    try std.testing.expectEqualStrings(
        \\TypeError:null or undefined are forbidden
        \\TypeError:null or undefined are forbidden
        \\TypeError:null or undefined are forbidden
        \\TypeError:not a function
        \\TypeError:not a function
        \\
    , stream.buffered());
}

test "Map.groupBy result uses the realm intrinsic prototype after global mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var IntrinsicMap = Map;
        \\function checkGroupBy() {
        \\  var grouped = IntrinsicMap.groupBy([1, 2, 3, 4], function(value) {
        \\    return value % 2 ? "odd" : "even";
        \\  });
        \\  assert.sameValue(Object.getPrototypeOf(grouped), IntrinsicMap.prototype);
        \\  assert.sameValue(grouped.size, 2);
        \\  assert.compareArray(grouped.get("odd"), [1, 3]);
        \\  assert.compareArray(grouped.get("even"), [2, 4]);
        \\}
        \\try {
        \\  globalThis.Map = function Polyfill() {};
        \\  checkGroupBy();
        \\  delete globalThis.Map;
        \\  checkGroupBy();
        \\} finally {
        \\  globalThis.Map = IntrinsicMap;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "RegExp call and String RegExpCreate use the realm intrinsic after global mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var IntrinsicRegExp = RegExp;
        \\function checkRegExpCreate() {
        \\  var called = IntrinsicRegExp("abc", "i");
        \\  assert.sameValue(Object.getPrototypeOf(called), IntrinsicRegExp.prototype);
        \\  assert.sameValue(called.source, "abc");
        \\  assert.sameValue(called.flags, "i");
        \\  var constructed = new IntrinsicRegExp("xyz");
        \\  assert.sameValue(Object.getPrototypeOf(constructed), IntrinsicRegExp.prototype);
        \\  var matches = [..."aba".matchAll("a")];
        \\  assert.sameValue(matches.length, 2);
        \\  assert.sameValue(matches[0][0], "a");
        \\  assert.sameValue(matches[1][0], "a");
        \\  var matched = "abc".match("b");
        \\  assert.sameValue(matched[0], "b");
        \\  assert.sameValue("abc".search("b"), 1);
        \\}
        \\try {
        \\  globalThis.RegExp = function Polyfill() {};
        \\  checkRegExpCreate();
        \\  delete globalThis.RegExp;
        \\  checkRegExpCreate();
        \\} finally {
        \\  globalThis.RegExp = IntrinsicRegExp;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "native Error Reflect.construct fallback uses the realm intrinsic after global mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function Fake() {}
        \\Fake.prototype = 1;
        \\function checkNativeError(intrinsic, expectedName) {
        \\  var thrown = Reflect.construct(intrinsic, ["msg"], Fake);
        \\  assert.sameValue(Object.getPrototypeOf(thrown), intrinsic.prototype);
        \\  assert.sameValue(thrown.name, expectedName);
        \\  assert.sameValue(thrown.message, "msg");
        \\}
        \\var IntrinsicTypeError = TypeError;
        \\var IntrinsicRangeError = RangeError;
        \\var IntrinsicEvalError = EvalError;
        \\try {
        \\  globalThis.TypeError = function Polyfill() {};
        \\  globalThis.RangeError = function Polyfill() {};
        \\  globalThis.EvalError = function Polyfill() {};
        \\  checkNativeError(IntrinsicTypeError, "TypeError");
        \\  checkNativeError(IntrinsicRangeError, "RangeError");
        \\  checkNativeError(IntrinsicEvalError, "EvalError");
        \\  delete globalThis.TypeError;
        \\  delete globalThis.RangeError;
        \\  delete globalThis.EvalError;
        \\  checkNativeError(IntrinsicTypeError, "TypeError");
        \\  checkNativeError(IntrinsicRangeError, "RangeError");
        \\  checkNativeError(IntrinsicEvalError, "EvalError");
        \\} finally {
        \\  globalThis.TypeError = IntrinsicTypeError;
        \\  globalThis.RangeError = IntrinsicRangeError;
        \\  globalThis.EvalError = IntrinsicEvalError;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Error.prototype.stack setter still recognizes the intrinsic after global mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var IntrinsicError = Error;
        \\var proto = IntrinsicError.prototype;
        \\function expectSetterRejects() {
        \\  var threw = false;
        \\  try {
        \\    proto.stack = "hijack";
        \\  } catch (e) {
        \\    threw = true;
        \\    assert.sameValue(e.name, "TypeError");
        \\  }
        \\  assert.sameValue(threw, true);
        \\  var desc = Object.getOwnPropertyDescriptor(proto, "stack");
        \\  assert.sameValue(typeof desc.get, "function");
        \\  assert.sameValue(typeof desc.set, "function");
        \\}
        \\expectSetterRejects();
        \\try {
        \\  globalThis.Error = function Polyfill() {};
        \\  expectSetterRejects();
        \\  delete globalThis.Error;
        \\  expectSetterRejects();
        \\} finally {
        \\  globalThis.Error = IntrinsicError;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "DisposableStack.move and dispose keep realm intrinsic prototypes after global mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var IntrinsicDisposableStack = DisposableStack;
        \\var IntrinsicAsyncDisposableStack = AsyncDisposableStack;
        \\var IntrinsicSuppressedError = SuppressedError;
        \\function checkMoveAndDispose() {
        \\  var stack = new IntrinsicDisposableStack();
        \\  var moved = stack.move();
        \\  assert.sameValue(Object.getPrototypeOf(moved), IntrinsicDisposableStack.prototype);
        \\  assert.sameValue(stack.disposed, true);
        \\  var asyncStack = new IntrinsicAsyncDisposableStack();
        \\  var asyncMoved = asyncStack.move();
        \\  assert.sameValue(Object.getPrototypeOf(asyncMoved), IntrinsicAsyncDisposableStack.prototype);
        \\  assert.sameValue(asyncStack.disposed, true);
        \\  var disposing = new IntrinsicDisposableStack();
        \\  disposing.use({ [Symbol.dispose]: function () { throw 1; } });
        \\  disposing.use({ [Symbol.dispose]: function () { throw 2; } });
        \\  var thrown = false;
        \\  try {
        \\    disposing.dispose();
        \\  } catch (e) {
        \\    thrown = true;
        \\    assert.sameValue(Object.getPrototypeOf(e), IntrinsicSuppressedError.prototype);
        \\    assert.sameValue(e.name, "SuppressedError");
        \\  }
        \\  assert.sameValue(thrown, true);
        \\}
        \\try {
        \\  globalThis.DisposableStack = function Polyfill() {};
        \\  globalThis.AsyncDisposableStack = function Polyfill() {};
        \\  globalThis.SuppressedError = function Polyfill() {};
        \\  checkMoveAndDispose();
        \\  delete globalThis.DisposableStack;
        \\  delete globalThis.AsyncDisposableStack;
        \\  delete globalThis.SuppressedError;
        \\  checkMoveAndDispose();
        \\} finally {
        \\  globalThis.DisposableStack = IntrinsicDisposableStack;
        \\  globalThis.AsyncDisposableStack = IntrinsicAsyncDisposableStack;
        \\  globalThis.SuppressedError = IntrinsicSuppressedError;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "JSON.parse uses realm intrinsic Object/Array prototypes after global mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var IntrinsicObject = Object;
        \\var IntrinsicArray = Array;
        \\var getProto = Object.getPrototypeOf;
        \\function checkJson() {
        \\  var parsed = JSON.parse('{"a":[1,2]}');
        \\  assert.sameValue(getProto(parsed), IntrinsicObject.prototype);
        \\  assert.sameValue(getProto(parsed.a), IntrinsicArray.prototype);
        \\  assert.sameValue(parsed.a.length, 2);
        \\  assert.sameValue(parsed.a[0], 1);
        \\  assert.sameValue(parsed.a[1], 2);
        \\}
        \\try {
        \\  globalThis.Object = function Polyfill() {};
        \\  globalThis.Array = function Polyfill() {};
        \\  checkJson();
        \\  delete globalThis.Object;
        \\  delete globalThis.Array;
        \\  checkJson();
        \\} finally {
        \\  globalThis.Object = IntrinsicObject;
        \\  globalThis.Array = IntrinsicArray;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "TypedArray Reflect.construct fallback uses the realm intrinsic after global mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var IntrinsicUint8Array = Uint8Array;
        \\function Fake() {}
        \\Fake.prototype = 1;
        \\function checkTypedArray() {
        \\  var view = Reflect.construct(IntrinsicUint8Array, [4], Fake);
        \\  assert.sameValue(Object.getPrototypeOf(view), IntrinsicUint8Array.prototype);
        \\  assert.sameValue(view.length, 4);
        \\}
        \\try {
        \\  globalThis.Uint8Array = function Polyfill() {};
        \\  checkTypedArray();
        \\  delete globalThis.Uint8Array;
        \\  checkTypedArray();
        \\} finally {
        \\  globalThis.Uint8Array = IntrinsicUint8Array;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "host map closure releases appended value when entry allocation fails" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const map_value = try engine.exec.collection_ops.constructBare(rt, 1);
    const map_object = objectFromValue(map_value);

    inline for (.{ 10, 11, 12, 13, 14, 15, 16, 17 }) |key| {
        _ = try engine.exec.collection_ops.methodCall(rt, map_value, 1, &.{ core.JSValue.int32(key), core.JSValue.int32(key) });
    }
    try std.testing.expectEqual(@as(usize, 8), map_object.collectionEntries().len);
    try std.testing.expectEqual(@as(usize, 8), map_object.collectionEntriesCapacity());

    // TGC S4-b: sweep first -- storage cells are collected carriers, so the
    // limit-triggered retry collection would otherwise drop the account below
    // the captured baseline.
    _ = rt.collectFull() catch {};
    const old_bytes = rt.allocation_diagnostics.allocated_bytes;
    const old_allocations = rt.allocation_diagnostics.allocation_count;
    rt.setNativeBytesLimitForTest(old_bytes + @sizeOf(core.string.String) + "mutated".len);
    try std.testing.expectError(
        error.OutOfMemory,
        mutateHeldCollectionThenThrow(rt, map_value, core.JSValue.int32(1)),
    );
    rt.setNativeBytesLimitForTest(null);

    try std.testing.expectEqual(old_bytes, rt.allocation_diagnostics.allocated_bytes);
    try std.testing.expectEqual(old_allocations, rt.allocation_diagnostics.allocation_count);
    try std.testing.expectEqual(@as(usize, 8), map_object.collectionEntries().len);
    try std.testing.expectEqual(@as(usize, 8), map_object.collectionActiveCount());
}

test "host map closure rolls back appended entry when size update fails" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const map_value = try engine.exec.collection_ops.constructBare(rt, 1);
    const map_object = objectFromValue(map_value);

    _ = try engine.exec.collection_ops.methodCall(rt, map_value, 1, &.{ core.JSValue.int32(1), core.JSValue.int32(11) });
    inline for (.{ 10, 11, 12, 13, 14, 15, 16 }) |key| {
        _ = try engine.exec.collection_ops.methodCall(rt, map_value, 1, &.{ core.JSValue.int32(key), core.JSValue.int32(key) });
    }
    try std.testing.expectEqual(@as(usize, 8), map_object.collectionEntries().len);
    try std.testing.expectEqual(@as(usize, 8), map_object.collectionEntriesCapacity());

    try fillOwnPropertyStorageForFailure(rt, map_object);
    _ = try map_object.deleteProperty(rt, core.atom.predefinedId("size", .string).?);

    const old_len = map_object.collectionEntries().len;
    const old_active = map_object.collectionActiveCount();
    // TGC S4-b: sweep first -- storage cells are collected carriers, so the
    // limit-triggered retry collection would otherwise drop the account below
    // the captured baseline.
    _ = rt.collectFull() catch {};
    const old_bytes = rt.allocation_diagnostics.allocated_bytes;

    rt.setNativeBytesLimitForTest(old_bytes + @sizeOf(core.string.String) + "mutated".len);
    try std.testing.expectError(
        error.OutOfMemory,
        mutateHeldCollectionThenThrow(rt, map_value, core.JSValue.int32(3)),
    );
    rt.setNativeBytesLimitForTest(null);

    const entries_slot = map_object.collectionEntriesSlot();
    const observed_len = entries_slot.items.len;
    const observed_active = map_object.collectionActiveCount();
    if (entries_slot.items.len > old_len) {
        entries_slot.items[old_len] = .{ .key = core.JSValue.undefinedValue(), .value = core.JSValue.undefinedValue(), .active = false };
        entries_slot.items = entries_slot.items.ptr[0..old_len];
        map_object.collectionActiveCountSlot().* = old_active;
        map_object.clearCollectionIndex(rt);
    }

    try std.testing.expectEqual(old_len, observed_len);
    try std.testing.expectEqual(old_active, observed_active);
    try std.testing.expectEqual(old_bytes, rt.allocation_diagnostics.allocated_bytes);
}

test "Set.prototype.isDisjointFrom propagates IteratorClose errors on early false" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\var closeError = new Test262Error("close-disjoint");
        \\var returnCalls = 0;
        \\var other = {
        \\  size: 1,
        \\  has: function() { return false; },
        \\  keys: function() {
        \\    return {
        \\      next: function() { return { done: false, value: 2 }; },
        \\      return: function() { returnCalls++; throw closeError; }
        \\    };
        \\  }
        \\};
        \\try {
        \\  new Set([1, 2, 3]).isDisjointFrom(other);
        \\  throw new Test262Error("expected IteratorClose to throw");
        \\} catch (error) {
        \\  assert.sameValue(error, closeError);
        \\}
        \\assert.sameValue(returnCalls, 1);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Set.prototype.isSupersetOf propagates IteratorClose errors on early false" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\var closeError = new Test262Error("close-superset");
        \\var returnCalls = 0;
        \\var other = {
        \\  size: 0,
        \\  has: function() { return true; },
        \\  keys: function() {
        \\    return {
        \\      next: function() { return { done: false, value: 99 }; },
        \\      return: function() { returnCalls++; throw closeError; }
        \\    };
        \\  }
        \\};
        \\try {
        \\  new Set([1]).isSupersetOf(other);
        \\  throw new Test262Error("expected IteratorClose to throw");
        \\} catch (error) {
        \\  assert.sameValue(error, closeError);
        \\}
        \\assert.sameValue(returnCalls, 1);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Set relation IteratorClose rejects a non-object return result" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\var returnCalls = 0;
        \\var other = {
        \\  size: 1,
        \\  has: function() { return false; },
        \\  keys: function() {
        \\    return {
        \\      next: function() { return { done: false, value: 2 }; },
        \\      return: function() { returnCalls++; return 42; }
        \\    };
        \\  }
        \\};
        \\assert.throws(TypeError, function() {
        \\  new Set([1, 2, 3]).isDisjointFrom(other);
        \\});
        \\assert.sameValue(returnCalls, 1);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Set relation next abrupt completion does not close the iterator" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();

    const result = try js.eval(
        \\var nextError = new Test262Error("next-error");
        \\var returnCalls = 0;
        \\var other = {
        \\  size: 1,
        \\  has: function() { return false; },
        \\  keys: function() {
        \\    return {
        \\      next: function() { throw nextError; },
        \\      return: function() {
        \\        returnCalls++;
        \\        throw new Test262Error("close-error");
        \\      }
        \\    };
        \\  }
        \\};
        \\var thrown;
        \\try {
        \\  new Set([1, 2, 3]).isDisjointFrom(other);
        \\} catch (error) {
        \\  thrown = error;
        \\}
        \\assert.sameValue(thrown, nextError);
        \\assert.sameValue(returnCalls, 0);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Set.prototype.union uses GetSetRecord order for set-like classes" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var observedOrder = [];
        \\function observableIterator() {
        \\  var values = ["a", "b", "c"];
        \\  var index = 0;
        \\  return {
        \\    get next() {
        \\      observedOrder.push("getting next");
        \\      return function() {
        \\        observedOrder.push("calling next");
        \\        return {
        \\          get done() {
        \\            observedOrder.push("getting done");
        \\            return index >= values.length;
        \\          },
        \\          get value() {
        \\            observedOrder.push("getting value");
        \\            return values[index++];
        \\          }
        \\        };
        \\      };
        \\    }
        \\  };
        \\}
        \\class MySetLike {
        \\  get size() {
        \\    observedOrder.push("getting size");
        \\    return {
        \\      valueOf: function() {
        \\        observedOrder.push("ToNumber(size)");
        \\        return 2;
        \\      }
        \\    };
        \\  }
        \\  get has() {
        \\    observedOrder.push("getting has");
        \\    return function() {
        \\      throw new Test262Error("union should not invoke has");
        \\    };
        \\  }
        \\  get keys() {
        \\    observedOrder.push("getting keys");
        \\    return function() {
        \\      observedOrder.push("calling keys");
        \\      return observableIterator();
        \\    };
        \\  }
        \\}
        \\var expectedOrder = [
        \\  "getting size",
        \\  "ToNumber(size)",
        \\  "getting has",
        \\  "getting keys",
        \\  "calling keys",
        \\  "getting next",
        \\  "calling next",
        \\  "getting done",
        \\  "getting value",
        \\  "calling next",
        \\  "getting done",
        \\  "getting value",
        \\  "calling next",
        \\  "getting done",
        \\  "getting value",
        \\  "calling next",
        \\  "getting done"
        \\];
        \\var combined = new Set(["a", "d"]).union(new MySetLike());
        \\assert.compareArray([...combined], ["a", "d", "b", "c"]);
        \\assert.compareArray(observedOrder, expectedOrder);
        \\var coercionCalls = 0;
        \\assert.throws(TypeError, function() {
        \\  new Set([1, 2]).union({
        \\    size: { valueOf: function() { coercionCalls++; return NaN; } },
        \\    has: function() {},
        \\    keys: function() { return observableIterator(); }
        \\  });
        \\});
        \\assert.sameValue(coercionCalls, 1);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Set.prototype.intersection consumes set-like keys as a direct iterator" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var log = [];
        \\var keysIterator = {};
        \\Object.defineProperty(keysIterator, Symbol.iterator, {
        \\  get: function() {
        \\    log.push("get @@iterator");
        \\    return function() { return keysIterator; };
        \\  }
        \\});
        \\Object.defineProperty(keysIterator, "next", {
        \\  get: function() {
        \\    log.push("get next");
        \\    return function() {
        \\      log.push("call next");
        \\      return { done: true };
        \\    };
        \\  }
        \\});
        \\var setLike = {
        \\  size: 0,
        \\  has: function() {
        \\    throw new Test262Error("intersection should not call has when other is smaller");
        \\  },
        \\  keys: function() {
        \\    log.push("call keys");
        \\    return keysIterator;
        \\  }
        \\};
        \\var result = new Set([1]).intersection(setLike);
        \\assert.compareArray([...result], []);
        \\assert.compareArray(log, ["call keys", "get next", "call next"]);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Set union methods copy receiver after reading set-like keys next" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function setLikeThatReplaces(set) {
        \\  return {
        \\    size: 0,
        \\    has: function() {
        \\      throw new Test262Error("set-like has should not be called");
        \\    },
        \\    keys: function() {
        \\      return {
        \\        get next() {
        \\          set.clear();
        \\          set.add(4);
        \\          return function() {
        \\            return { done: true };
        \\          };
        \\        }
        \\      };
        \\    }
        \\  };
        \\}
        \\var unionBase = new Set([1, 2, 3]);
        \\assert.compareArray([...unionBase.union(setLikeThatReplaces(unionBase))], [4]);
        \\var symmetricBase = new Set([1, 2, 3]);
        \\assert.compareArray([...symmetricBase.symmetricDifference(setLikeThatReplaces(symmetricBase))], [4]);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Set.prototype.difference has branch ignores entries appended by receiver mutation" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var seen = [];
        \\var set = new Set([1, 2, 3, 4]);
        \\var setLike = {
        \\  size: 100,
        \\  has: function(value) {
        \\    seen.push(value);
        \\    if (seen.length === 1) {
        \\      set.clear();
        \\      set.add(11);
        \\      set.add(22);
        \\    }
        \\    return true;
        \\  },
        \\  keys: function() {
        \\    throw new Test262Error("difference should not call keys when other is larger");
        \\  }
        \\};
        \\assert.compareArray([...set.difference(setLike)], []);
        \\assert.compareArray([...set], [11, 22]);
        \\assert.compareArray(seen, [1, 2, 3, 4]);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "URI globals use observable string coercion and reject malformed UTF-8" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var object = {
        \\  valueOf: function() { return "^"; },
        \\  toString: function() { return " "; }
        \\};
        \\assert.sameValue(encodeURI(object), "%20");
        \\assert.sameValue(encodeURIComponent(object), "%20");
        \\assert.sameValue(decodeURI({ toString: function() { return "%5E"; } }), "^");
        \\assert.sameValue(decodeURIComponent({ toString: function() { return "%5E"; } }), "^");
        \\var originalFromCharCode = String.fromCharCode;
        \\String.fromCharCode = function() { return "patched"; };
        \\assert.sameValue(decodeURI("%F0%A0%80%80") === String.fromCharCode(0xD840, 0xDC00), false);
        \\String.fromCharCode = originalFromCharCode;
        \\var threw = false;
        \\try { decodeURIComponent("%ED%A0%80"); } catch (e) { threw = e instanceof URIError; }
        \\assert.sameValue(threw, true);
        \\assert.sameValue(encodeURI(), "undefined");
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "URI four byte decode range preserves globals and completion" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function decimalToPercentHexString(n) {
        \\  var hex = "0123456789ABCDEF";
        \\  return "%" + hex[(n >> 4) & 0xf] + hex[n & 0xf];
        \\}
        \\var count = 0;
        \\for (var indexB3 = 0x80; indexB3 <= 0x80; indexB3++) {
        \\  var hexB1_B2_B3 = "%F0%A0" + decimalToPercentHexString(indexB3);
        \\  for (var indexB4 = 0x80; indexB4 <= 0x83; indexB4++) {
        \\    var hexB1_B2_B3_B4 = hexB1_B2_B3 + decimalToPercentHexString(indexB4);
        \\    var index = (0xF0 & 0x07) * 0x40000 + (0xA0 & 0x3F) * 0x1000 + (indexB3 & 0x3F) * 0x40 + (indexB4 & 0x3F);
        \\    var L = ((index - 0x10000) & 0x03FF) + 0xDC00;
        \\    var H = (((index - 0x10000) >> 10) & 0x03FF) + 0xD800;
        \\    if (decodeURIComponent(hexB1_B2_B3_B4) === String.fromCharCode(H, L)) count++;
        \\  }
        \\}
        \\assert.sameValue(count, 4);
        \\assert.sameValue(indexB3, 0x81);
        \\assert.sameValue(indexB4, 0x84);
        \\assert.sameValue(hexB1_B2_B3, "%F0%A0%80");
        \\assert.sameValue(hexB1_B2_B3_B4, "%F0%A0%80%83");
        \\assert.sameValue(index, 131075);
        \\assert.sameValue(H, 55360);
        \\assert.sameValue(L, 56323);
        \\assert.sameValue(eval(`
        \\function d(n) {
        \\  var hex = "0123456789ABCDEF";
        \\  return "%" + hex[(n >> 4) & 0xf] + hex[n & 0xf];
        \\}
        \\var c = 0;
        \\for (var b3 = 0x80; b3 <= 0x80; b3++) {
        \\  var h3 = "%F0%A0" + d(b3);
        \\  for (var b4 = 0x80; b4 <= 0x83; b4++) {
        \\    var h4 = h3 + d(b4);
        \\    var cp = (0xF0 & 0x07) * 0x40000 + (0xA0 & 0x3F) * 0x1000 + (b3 & 0x3F) * 0x40 + (b4 & 0x3F);
        \\    var lo = ((cp - 0x10000) & 0x03FF) + 0xDC00;
        \\    var hi = (((cp - 0x10000) >> 10) & 0x03FF) + 0xD800;
        \\    if (decodeURI(h4) === String.fromCharCode(hi, lo)) c++;
        \\  }
        \\}
        \\`), 3);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "URI decodeUriUnits walks latin1 and utf16 widths" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    // ASCII-only "%XX" uses decodeStringDataFast. A leading non-ASCII
    // unit forces decodeUriUnits for both latin1 and utf16 storage.
    const result = try js.eval(
        \\assert.sameValue(decodeURI(String.fromCharCode(0xA0) + "%41"), String.fromCharCode(0xA0, 0x41));
        \\assert.sameValue(decodeURI(String.fromCharCode(0x100) + "%41"), String.fromCharCode(0x100, 0x41));
        \\assert.sameValue(decodeURI(String.fromCharCode(0xA0) + "%23"), String.fromCharCode(0xA0) + "%23");
        \\assert.sameValue(decodeURIComponent(String.fromCharCode(0xA0) + "%23"), String.fromCharCode(0xA0, 0x23));
        \\assert.sameValue(decodeURI(String.fromCharCode(0x100) + "%23"), String.fromCharCode(0x100) + "%23");
        \\assert.sameValue(decodeURIComponent(String.fromCharCode(0x100) + "%23"), String.fromCharCode(0x100, 0x23));
        \\assert.sameValue(
        \\  decodeURI(String.fromCharCode(0xA0) + "%F0%A0%80%80"),
        \\  String.fromCharCode(0xA0, 0xD840, 0xDC00)
        \\);
        \\var latin1Bad = false;
        \\try { decodeURI(String.fromCharCode(0xA0) + "%ZZ"); } catch (e) { latin1Bad = e instanceof URIError; }
        \\assert.sameValue(latin1Bad, true);
        \\var utf16Bad = false;
        \\try { decodeURI(String.fromCharCode(0x100) + "%ZZ"); } catch (e) { utf16Bad = e instanceof URIError; }
        \\assert.sameValue(utf16Bad, true);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "ArrayBuffer construct args share maxByteLength walk" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var ab = new ArrayBuffer(8, { maxByteLength: 16 });
        \\assert.sameValue(ab.byteLength, 8);
        \\assert.sameValue(ab.maxByteLength, 16);
        \\assert.sameValue(ab.resizable, true);
        \\assert.sameValue(ab instanceof ArrayBuffer, true);
        \\var sab = new SharedArrayBuffer(8, { maxByteLength: 16 });
        \\assert.sameValue(sab.byteLength, 8);
        \\assert.sameValue(sab.maxByteLength, 16);
        \\assert.sameValue(sab.growable, true);
        \\assert.sameValue(sab instanceof SharedArrayBuffer, true);
        \\assert.sameValue(sab instanceof ArrayBuffer, false);
        \\assert.sameValue(new ArrayBuffer(4).resizable, false);
        \\var abRange = false;
        \\try { new ArrayBuffer(8, { maxByteLength: 4 }); } catch (e) { abRange = e instanceof RangeError; }
        \\assert.sameValue(abRange, true);
        \\var sabRange = false;
        \\try { new SharedArrayBuffer(8, { maxByteLength: 4 }); } catch (e) { sabRange = e instanceof RangeError; }
        \\assert.sameValue(sabRange, true);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "destructured parameter default class keeps initialized parameter bindings" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\let f = ([cls = class {}, named = class Named {}]) => {
        \\  assert.sameValue(cls.name, "cls");
        \\  assert.sameValue(named.name, "Named");
        \\};
        \\f([]);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "top-level lexical destructuring reuses its predeclared global cells" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\let { first } = { first: 1 };
        \\const [second] = [2];
        \\assert.sameValue(first, 1);
        \\assert.sameValue(second, 2);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "for-of var destructuring predeclares generic binding patterns" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var seen = 0;
        \\for (var [first = 23] of [[undefined]]) seen += first;
        \\for (var { value: second } of [{ value: 19 }]) seen += second;
        \\assert.sameValue(seen, 42);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "block function closures keep the current lexical binding cells" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function outer() {
        \\  {
        \\    let z = 4;
        \\    const v = 6;
        \\    function read() { return z + v; }
        \\    assert.sameValue(read(), 10);
        \\  }
        \\}
        \\outer();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "nested assignment patterns preserve yield identifier and expression grammar" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var yield = "key";
        \\var direct = {};
        \\[[direct[yield]]] = [[22]];
        \\assert.sameValue(direct.key, 22);
        \\var suspended = {};
        \\var iterator = (function* () {
        \\  [[suspended[yield]]] = [[23]];
        \\})();
        \\assert.sameValue(iterator.next().done, false);
        \\assert.sameValue(suspended.key, undefined);
        \\assert.sameValue(iterator.next("key").done, true);
        \\assert.sameValue(suspended.key, 23);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "class field initializers inherit QuickJS arguments grammar" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\for (const source of [
        \\  "class C { static value = arguments; }",
        \\  "class C { static value = () => arguments; }",
        \\  "class C { value = arguments; }",
        \\]) {
        \\  let syntax = false;
        \\  try { eval(source); } catch (error) { syntax = error instanceof SyntaxError; }
        \\  assert.sameValue(syntax, true);
        \\}
        \\class Allowed { static method() { return arguments.length; } }
        \\assert.sameValue(Allowed.method(1, 2), 2);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "captured derived this binding can only be initialized once" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\let callSuperAgain;
        \\class Base {}
        \\class Derived extends Base {
        \\  constructor() {
        \\    super();
        \\    callSuperAgain = () => super();
        \\  }
        \\}
        \\new Derived();
        \\assert.throws(ReferenceError, callSuperAgain);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "class name binding is in TDZ throughout its heritage expression" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\for (const source of [
        \\  "class Inner extends Inner {}",
        \\  "class Inner extends (Inner) {}",
        \\  "var Outer = class Inner extends Inner {}",
        \\]) {
        \\  assert.throws(ReferenceError, () => eval(source));
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "class computed names observe the class name TDZ" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function expectComputedNameTdz(run) {
        \\  var threw = false;
        \\  try { run(); } catch (e) { threw = e instanceof ReferenceError; }
        \\  assert.sameValue(threw, true);
        \\}
        \\expectComputedNameTdz(() => { class C { [C]() {} } });
        \\expectComputedNameTdz(() => { var B = class C { [C]() {} }; });
        \\expectComputedNameTdz(() => { class C { static [C]() {} } });
        \\var named = class C { m() { return C; } };
        \\assert.sameValue(named.prototype.m(), named);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Array and String iterator prototypes inherit @@iterator from Iterator.prototype" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function expectIteratorChain(iterator) {
        \\  var proto1 = Object.getPrototypeOf(iterator);
        \\  var proto2 = Object.getPrototypeOf(proto1);
        \\  assert.sameValue(proto2.hasOwnProperty(Symbol.iterator), true);
        \\  assert.sameValue(proto1.hasOwnProperty(Symbol.iterator), false);
        \\  assert.sameValue(iterator.hasOwnProperty(Symbol.iterator), false);
        \\  assert.sameValue(iterator[Symbol.iterator](), iterator);
        \\}
        \\expectIteratorChain([][Symbol.iterator]());
        \\expectIteratorChain(""[Symbol.iterator]());
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "Object.assign writes through a proxy set trap" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\var set = [];
        \\var p = new Proxy({}, { set: function (o, k, v) { set.push(k); o[k] = v; return true; }});
        \\Object.assign(p, { foo: 1, bar: 2 });
        \\assert.sameValue(set + "", "foo,bar");
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "String match and search Get a proxy matcher then ToPrimitive" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function expectWellKnownThenToPrimitive(run, wellKnown) {
        \\  var get = [];
        \\  var proxied = {};
        \\  proxied[Symbol.toPrimitive] = Function();
        \\  var p = new Proxy(proxied, { get: function (o, k) { get.push(k); return o[k]; }});
        \\  run(p);
        \\  assert.sameValue(get[0], wellKnown);
        \\  assert.sameValue(get[1], Symbol.toPrimitive);
        \\  assert.sameValue(get.length, 2);
        \\}
        \\expectWellKnownThenToPrimitive((p) => "".match(p), Symbol.match);
        \\expectWellKnownThenToPrimitive((p) => "".search(p), Symbol.search);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "class static blocks use their installed receiver as the super home object" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function Parent() {}
        \\Parent.inherited = 42;
        \\let observed;
        \\class Child extends Parent {
        \\  static { observed = super.inherited; }
        \\}
        \\assert.sameValue(observed, 42);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "body function declarations reuse same-name parameter bindings" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\function declarationWins(x) {
        \\  assert.sameValue(typeof x, "function");
        \\  assert.sameValue(x(), 42);
        \\  function x() { return 42; }
        \\}
        \\declarationWins();
        \\function declarationWinsArguments(arguments) {
        \\  assert.sameValue(typeof arguments, "function");
        \\  function arguments() {}
        \\}
        \\declarationWinsArguments(1);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "parameter-expression and body environments classify body functions by recorded scope" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\const f = (p = eval("var arguments = 'parameter'"), read = () => arguments) => {
        \\  function arguments() { return "body"; }
        \\  assert.sameValue(arguments(), "body");
        \\  assert.sameValue(read(), "parameter");
        \\};
        \\f();
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "eval source conversion combines valid UTF-16 surrogate pairs" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.eval(
        \\const rawUnicodePattern = eval(`/\uD83D\uDC38/u`);
        \\assert.sameValue(rawUnicodePattern.test("\u{1F438}"), true);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "invalid opcode reports invalid bytecode without context exception" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();

    const function = try makeFixture(rt, ctx, .{ .code = &.{255}, .stack_size = 0 });
    defer function.release(rt);
    try std.testing.expectError(error.InvalidBytecode, runFixture(rt, ctx, function.fb));
    try std.testing.expect(!ctx.hasException());
}

test "module top-level await works in object computed property names" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.evalModule(
        \\let o = { [await 9]: 9 };
        \\assert.sameValue(o[await 9], 9);
        \\assert.sameValue(o[String(await 9)], 9);
    );

    try std.testing.expect(result.is(.undefined_value));
}

test "module top-level await works in class computed fields inside try" {
    const js = helpers.sharedTestEngine();
    defer helpers.endSharedTest();

    const result = try js.evalModule(
        \\try {
        \\  let C = class {
        \\    [await 9] = 9;
        \\    static [await 9] = 9;
        \\  };
        \\  let c = new C();
        \\  assert.sameValue(c[await 9], 9);
        \\  assert.sameValue(C[await 9], 9);
        \\  assert.sameValue(c[String(await 9)], 9);
        \\  assert.sameValue(C[String(await 9)], 9);
        \\} catch (e) {
        \\  throw e;
        \\}
    );

    try std.testing.expect(result.is(.undefined_value));
}

fn fillOwnPropertyStorageForFailure(rt: *core.JSRuntime, object: *core.Object) !void {
    var index: usize = 0;
    while (object.shape_ref.prop_count < object.shape_ref.props().len or object.shape_ref.prop_count < object.shape_ref.props().len) : (index += 1) {
        if (index > 512) return error.TestUnexpectedResult;
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "fill_{d}", .{index});
        const atom_id = try rt.internAtom(name);
        try object.defineOwnProperty(rt, atom_id, core.Descriptor.data(core.JSValue.int32(@intCast(index)), .all));
    }
}

test "Math.min/max and hasOwnProperty exec_direct arms keep the qjs semantics on the miss legs" {
    // Expected text generated by the pinned qjs yardstick
    // (/home/aneryu/quickjs-zjs-ref/qjs) on the same source: the number
    // fast leg (int32 / float64, NaN, signed zero) and every miss leg
    // (ToNumber on strings / booleans / nullish / objects, Symbol
    // TypeError; proxy trap, typed-array canonical index, primitive
    // receivers, arguments, key ToPrimitive, null receiver ordering).
    try helpers.expectPrints(
        \\var max = Math.max, min = Math.min;
        \\print(max(1, 7, 3), min(1, 7, 3), max(4), min(4), max(), min());
        \\print(max(1.5, 2, 0.25), min(1.5, 2, 0.25), max(2.0, 1), min(2.5, 3.5));
        \\print(max(1, NaN, 9), min(NaN, 2), max(1, 2, NaN));
        \\print(1 / max(-0, 0), 1 / min(0, -0), 1 / max(-0, -0), 1 / min(0, 0));
        \\print(max(1, "5", 2), min("3", 1), max(true, 0), min(null, 1), max(undefined, 1), min(1, undefined));
        \\var calls = [];
        \\var boxed = { valueOf: function() { calls.push("v"); return 8; } };
        \\print(max(1, boxed, 3), min(boxed, 1), calls.join(","));
        \\print(max(2147483647, 1), min(-2147483648, 0), max(1e300, 1), min(-1e300, 1));
        \\try { max(1, Symbol()); } catch (e) { print(e instanceof TypeError); }
        \\var o = { k: 1, 0: "zero" };
        \\print(o.hasOwnProperty("k"), o.hasOwnProperty("m"), o.hasOwnProperty(0), o.hasOwnProperty(1), o.hasOwnProperty("0"), o.hasOwnProperty(-1));
        \\print(o.hasOwnProperty("toString"), Object.prototype.hasOwnProperty("toString"), o.hasOwnProperty(), o.hasOwnProperty(undefined));
        \\var u = { undefined: 1 };
        \\print(u.hasOwnProperty(), u.hasOwnProperty("undefined"));
        \\var sym = Symbol("s");
        \\var so = {}; so[sym] = 1;
        \\print(so.hasOwnProperty(sym), o.hasOwnProperty(sym));
        \\var arr = [1, , 3];
        \\print(arr.hasOwnProperty(0), arr.hasOwnProperty(1), arr.hasOwnProperty(2), arr.hasOwnProperty("length"), arr.hasOwnProperty(3));
        \\print("abc".hasOwnProperty(1), "abc".hasOwnProperty(3), "abc".hasOwnProperty("length"), (5).hasOwnProperty("x"));
        \\var ta = new Uint8Array(2);
        \\print(ta.hasOwnProperty(0), ta.hasOwnProperty(1), ta.hasOwnProperty(2), ta.hasOwnProperty("-0"), ta.hasOwnProperty("1.5"));
        \\var trapped = [];
        \\var px = new Proxy({ a: 1 }, { getOwnPropertyDescriptor: function(t, k) { trapped.push(String(k)); return Reflect.getOwnPropertyDescriptor(t, k); } });
        \\print(px.hasOwnProperty("a"), px.hasOwnProperty("b"), trapped.join(","));
        \\var keyCalls = [];
        \\var key = { toString: function() { keyCalls.push("ts"); return "k"; } };
        \\print(o.hasOwnProperty(key), keyCalls.join(","));
        \\function f() { return arguments.hasOwnProperty(0) + "/" + arguments.hasOwnProperty(1) + "/" + arguments.hasOwnProperty("length"); }
        \\print(f(1));
        \\var getterHit = 0;
        \\var g = Object.defineProperty({}, "acc", { get: function() { getterHit++; return 1; }, configurable: true });
        \\print(g.hasOwnProperty("acc"), getterHit);
        \\try { Object.prototype.hasOwnProperty.call(null, "k"); } catch (e) { print(e instanceof TypeError); }
        \\try { Object.prototype.hasOwnProperty.call(undefined, "k"); } catch (e) { print(e instanceof TypeError); }
        \\var order = [];
        \\try { Object.prototype.hasOwnProperty.call(null, { toString: function() { order.push("key"); return "k"; } }); } catch (e) { order.push(e.constructor.name); }
        \\print(order.join(","));
        \\var big = {}; for (var i = 0; i < 40; i++) big["p" + i] = i;
        \\print(big.hasOwnProperty("p39"), big.hasOwnProperty("p40"), big.hasOwnProperty("p" + 7));
        \\print(Object.hasOwn(o, "k"), o.propertyIsEnumerable("k"));
    , "7 1 4 4 -Infinity Infinity\n" ++
        "2 0.25 2 2.5\n" ++
        "NaN NaN NaN\n" ++
        "Infinity -Infinity -Infinity Infinity\n" ++
        "5 1 1 0 NaN NaN\n" ++
        "8 1 v,v\n" ++
        "2147483647 -2147483648 1e+300 -1e+300\n" ++
        "true\n" ++
        "true false true false true false\n" ++
        "false true false false\n" ++
        "true true\n" ++
        "true false\n" ++
        "true false true true false\n" ++
        "true false true false\n" ++
        "true true false false false\n" ++
        "true false a,b\n" ++
        "true ts\n" ++
        "true/false/true\n" ++
        "true 0\n" ++
        "true\n" ++
        "true\n" ++
        "key,TypeError\n" ++
        "true false true\n" ++
        "true true\n");
}

test "native callee realm constructor conversion errors" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    var bytes: [4000]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    _ = try js.evalWithOutput(
        \\const R = $262.createRealm().global;
        \\const cases = [
        \\ ['Date', () => new R.Date(Symbol())],
        \\ ['String', () => new R.String(Symbol())],
        \\ ['Number', () => new R.Number(Symbol())],
        \\ ['Promise', () => new R.Promise(0)],
        \\ ['Map', () => new R.Map(0)],
        \\ ['Set', () => new R.Set(0)],
        \\ ['WeakMap', () => new R.WeakMap(0)],
        \\ ['WeakRef', () => new R.WeakRef(0)],
        \\ ['FinalizationRegistry', () => new R.FinalizationRegistry(0)],
        \\ ['DataView', () => new R.DataView(0)],
        \\ ['ArrayBuffer', () => new R.ArrayBuffer(Symbol())],
        \\ ['RegExp', () => new R.RegExp(Symbol())],
        \\ ['Error', () => new R.Error(Symbol())]
        \\];
        \\for (const [name, fn] of cases) {
        \\  try { fn(); print(name + ':no-error'); }
        \\  catch (e) { print(name + ':' + (e instanceof R.TypeError ? 'foreign' : e instanceof TypeError ? 'caller' : e.name)); }
        \\}
    , &out);
    try std.testing.expectEqualStrings("Date:foreign\nString:foreign\nNumber:foreign\nPromise:foreign\nMap:foreign\nSet:foreign\nWeakMap:foreign\nWeakRef:foreign\nFinalizationRegistry:foreign\nDataView:foreign\nArrayBuffer:foreign\nRegExp:foreign\nError:foreign\n", out.buffered());
}

test "native callee realm call conversion errors and user exceptions" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    var bytes: [2000]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    _ = try js.evalWithOutput(
        \\const R = $262.createRealm().global;
        \\const cases = [
        \\ ['Number', () => R.Number(Symbol())],
        \\ ['RegExp', () => R.RegExp(Symbol())],
        \\ ['Error', () => R.Error(Symbol())],
        \\ ['Math.abs', () => R.Math.abs(Symbol())],
        \\ ['JSON.parse', () => R.JSON.parse('{')]
        \\];
        \\for (const [name, fn] of cases) {
        \\  try { fn(); print(name + ':no-error'); }
        \\  catch (e) { print(name + ':' + (Object.getPrototypeOf(e) === R[e.name].prototype ? 'foreign' : 'caller')); }
        \\}
        \\const sentinel = new TypeError('user');
        \\let caught = false;
        \\try { new R.Date({[Symbol.toPrimitive](){throw sentinel}}); }
        \\catch (e) { caught = true; assert.sameValue(e, sentinel); }
        \\assert.sameValue(caught, true);
        \\assert.sameValue(Function.prototype(), undefined);
    , &out);
    try std.testing.expectEqualStrings("Number:foreign\nRegExp:foreign\nError:foreign\nMath.abs:foreign\nJSON.parse:foreign\n", out.buffered());
}

test "native callee realm preserves argument evaluation and constructor forwarding" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval(
        \\const R = $262.createRealm().global;
        \\function expectError(C, fn) {
        \\  let caught = false;
        \\  try { fn(); } catch (e) {
        \\    caught = true;
        \\    assert.sameValue(Object.getPrototypeOf(e), C.prototype);
        \\  }
        \\  assert.sameValue(caught, true);
        \\}
        \\// Evaluating the argument still belongs to the calling code.
        \\expectError(TypeError, () => new R.Date(+Symbol()));
        \\expectError(TypeError, () => new R.Math.abs());
        \\// The constructor's own conversion belongs to its realm, including
        \\// the error after a user coercion callback returns an invalid value.
        \\expectError(R.TypeError, () => new R.Date({[Symbol.toPrimitive]() { return {}; }}));
        \\expectError(R.TypeError, () => new (R.Date.bind(null))(Symbol()));
        \\expectError(R.TypeError, () => new (new Proxy(R.Date, {}))(Symbol()));
        \\function LocalTarget() {}
        \\expectError(R.TypeError, () => Reflect.construct(R.Date, [Symbol()], LocalTarget));
        \\assert.sameValue(Object.getPrototypeOf(Reflect.construct(R.Date, [0], LocalTarget)), LocalTarget.prototype);
        \\assert.sameValue(Object.getPrototypeOf(new R.Date(0)), R.Date.prototype);
        \\// A callback's own exception is never rebuilt in the callee realm.
        \\const sentinel = new TypeError('user');
        \\for (const run of [x => R.Number(x), x => new R.Number(x), x => new R.Date(x)]) {
        \\  let caught = false;
        \\  try { run({[Symbol.toPrimitive]() { throw sentinel; }}); }
        \\  catch (e) { caught = true; assert.sameValue(e, sentinel); }
        \\  assert.sameValue(caught, true);
        \\}
    );
}

fn pr0ObjectFromValue(value: core.JSValue) !*core.Object {
    const header = value.refHeader() orelse return error.TestUnexpectedResult;
    return core.Object.fromHeader(header);
}

test "PR0 lock official resolver Get then once self-resolution TypeError and shared once-state" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const ctx = js.context;
    const rt = js.runtime;
    const global = try engine.exec.zjs_vm.contextGlobal(ctx);
    const promise_proto = engine.exec.promise_ops.promisePrototypeFromGlobal(rt, global);
    const call_main = engine.exec.call_runtime.callValueOrBytecodeRoot;
    const undef = core.JSValue.undefinedValue();

    const makePair = struct {
        fn run(c: *core.JSContext, g: *core.Object, proto: ?*core.Object) !struct {
            promise: *core.Object,
            resolve: core.JSValue,
            reject: core.JSValue,
        } {
            const promise_val = try core.promise.constructWithPrototype(c, proto);
            const pair = try engine.exec.promise_ops.createPromiseResolvingPair(c.runtime, g, promise_val);
            return .{
                .promise = try pr0ObjectFromValue(promise_val),
                .resolve = pair.resolve,
                .reject = pair.reject,
            };
        }
    }.run;

    {
        const pair = try makePair(ctx, global, promise_proto);
        const resolve_obj = try pr0ObjectFromValue(pair.resolve);
        const reject_obj = try pr0ObjectFromValue(pair.reject);
        const resolve_state = resolve_obj.functionPromiseResolvingState() orelse return error.TestUnexpectedResult;
        const reject_state = reject_obj.functionPromiseResolvingState() orelse return error.TestUnexpectedResult;
        try std.testing.expect(resolve_state.same(reject_state));
        try std.testing.expect(!resolve_obj.functionPromiseResolvingReject());
        try std.testing.expect(reject_obj.functionPromiseResolvingReject());
    }

    {
        const pair = try makePair(ctx, global, promise_proto);
        const thenable = try js.evalWithOptions(
            \\({ get then() { globalThis.__pr1ThenGets = (globalThis.__pr1ThenGets || 0) + 1; globalThis.__pr1ThenCalls = (globalThis.__pr1ThenCalls || 0); return function (resolve) { globalThis.__pr1ThenCalls += 1; resolve(42); }; } })
        , .{ .filename = "<repl>" });
        const result = try call_main(ctx, global, undef, pair.resolve, &.{thenable});
        try std.testing.expect(result.is(.undefined_value));
        try std.testing.expect(pair.promise.promiseResult() == null);
        try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
        const gets_key = try rt.internAtom("__pr1ThenGets");
        const calls_key = try rt.internAtom("__pr1ThenCalls");
        try std.testing.expectEqual(@as(?i32, 1), (try global.getProperty(gets_key)).as(.int));
        try std.testing.expectEqual(@as(?i32, 0), (try global.getProperty(calls_key)).as(.int));

        var drained: usize = 0;
        while (drained < 8) : (drained += 1) {
            const status = try engine.exec.promise_ops.drainOnePendingJob(ctx);
            if (status == .empty) break;
            try std.testing.expectEqual(core.jobs.RunOneStatus.success, status);
        }
        try std.testing.expectEqual(@as(?i32, 42), pair.promise.promiseResult().?.as(.int));
        try std.testing.expect(!pair.promise.promiseIsRejected());
        const gets_after = try js.evalWithOptions("globalThis.__pr1ThenGets || 0", .{ .filename = "<repl>" });
        const calls_after = try js.evalWithOptions("globalThis.__pr1ThenCalls || 0", .{ .filename = "<repl>" });
        try std.testing.expectEqual(@as(?i32, 1), gets_after.as(.int));
        try std.testing.expectEqual(@as(?i32, 1), calls_after.as(.int));
    }

    {
        const pair = try makePair(ctx, global, promise_proto);
        const result = try call_main(ctx, global, undef, pair.resolve, &.{pair.promise.value()});
        try std.testing.expect(result.is(.undefined_value));
        try expectRejectedPromiseNamedError(&js, pair.promise.value(), "TypeError", "promise self resolution");
    }

    {
        const pair = try makePair(ctx, global, promise_proto);
        const never_thenable = try js.evalWithOptions("({ then() {} })", .{ .filename = "<repl>" });
        _ = try call_main(ctx, global, undef, pair.resolve, &.{never_thenable});
        _ = try call_main(ctx, global, undef, pair.reject, &.{core.JSValue.int32(99)});
        try std.testing.expect(pair.promise.promiseResult() == null);
        const resolve_state = (try pr0ObjectFromValue(pair.resolve)).functionPromiseResolvingState() orelse return error.TestUnexpectedResult;
        try std.testing.expect((try pr0ObjectFromValue(resolve_state)).promiseAlreadyResolved());
    }
}

test "PR0 lock createPromiseResolvingPair shares once-state" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const ctx = js.context;
    const rt = js.runtime;
    const global = try engine.exec.zjs_vm.contextGlobal(ctx);
    const promise_proto = engine.exec.promise_ops.promisePrototypeFromGlobal(rt, global);
    const never_thenable = try js.evalWithOptions("({ then() {} })", .{ .filename = "<repl>" });

    const pair_promise_val = try core.promise.constructWithPrototype(ctx, promise_proto);
    const pair = try engine.exec.promise_ops.createPromiseResolvingPair(rt, global, pair_promise_val);
    const pair_resolve_state = (try pr0ObjectFromValue(pair.resolve)).functionPromiseResolvingState() orelse return error.TestUnexpectedResult;
    const pair_reject_state = (try pr0ObjectFromValue(pair.reject)).functionPromiseResolvingState() orelse return error.TestUnexpectedResult;
    try std.testing.expect(pair_resolve_state.same(pair_reject_state));

    _ = try engine.exec.call_runtime.callValueOrBytecodeRoot(
        ctx,
        global,
        core.JSValue.undefinedValue(),
        pair.resolve,
        &.{never_thenable},
    );
    _ = try engine.exec.call_runtime.callValueOrBytecodeRoot(
        ctx,
        global,
        core.JSValue.undefinedValue(),
        pair.reject,
        &.{core.JSValue.int32(99)},
    );
    const pair_promise = try pr0ObjectFromValue(pair_promise_val);
    try std.testing.expect(pair_promise.promiseResult() == null);
    try std.testing.expect((try pr0ObjectFromValue(pair_resolve_state)).promiseAlreadyResolved());
}

test "Promise.withResolvers shares once-state so thenable resolve ignores later reject" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const ctx = js.context;
    const global = try engine.exec.zjs_vm.contextGlobal(ctx);
    const never_thenable = try js.evalWithOptions("({ then() {} })", .{ .filename = "<repl>" });

    const wr_value = try js.evalWithOptions("Promise.withResolvers()", .{ .filename = "<repl>" });
    const wr = try pr0ObjectFromValue(wr_value);
    const wr_promise_val = try wr.getProperty(core.atom.ids.promise);
    const wr_resolve = try wr.getProperty(core.atom.ids.resolve);
    const wr_reject = try wr.getProperty(core.atom.ids.reject);
    const wr_resolve_state = (try pr0ObjectFromValue(wr_resolve)).functionPromiseResolvingState() orelse return error.TestUnexpectedResult;
    const wr_reject_state = (try pr0ObjectFromValue(wr_reject)).functionPromiseResolvingState() orelse return error.TestUnexpectedResult;
    try std.testing.expect(wr_resolve_state.same(wr_reject_state));

    _ = try engine.exec.call_runtime.callValueOrBytecodeRoot(
        ctx,
        global,
        core.JSValue.undefinedValue(),
        wr_resolve,
        &.{never_thenable},
    );
    _ = try engine.exec.call_runtime.callValueOrBytecodeRoot(
        ctx,
        global,
        core.JSValue.undefinedValue(),
        wr_reject,
        &.{core.JSValue.int32(99)},
    );
    const wr_promise = try pr0ObjectFromValue(wr_promise_val);
    try std.testing.expect(wr_promise.promiseResult() == null);
    try std.testing.expect((try pr0ObjectFromValue(wr_resolve_state)).promiseAlreadyResolved());
}

test "a native function without a call record throws TypeError whatever its name" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const ctx = js.context;
    const global = try engine.exec.zjs_vm.contextGlobal(ctx);

    const named = try core.function.nativeFunction(ctx, "Number", 0);
    const empty = try core.function.nativeFunction(ctx, "", 0);

    // A decodable id with no record in its domain is not callable either.
    const miss = try core.function.nativeFunction(ctx, "Object", 0);
    const miss_object = try pr0ObjectFromValue(miss);
    miss_object.nativeFunctionIdSlot().* = core.function.nativeBuiltinId(.promise, 999);
    try std.testing.expect(engine.exec.internal_builtins.lookup(core.function.NativeBuiltinDomain.promise, 999) == null);

    const call_main = engine.exec.call_runtime.callValueOrBytecodeRoot;
    const undef = core.JSValue.undefinedValue();
    for ([_]core.JSValue{ named, empty, miss }) |callee| {
        try std.testing.expectError(error.TypeError, call_main(ctx, global, undef, callee, &.{core.JSValue.int32(7)}));
        if (ctx.hasException()) ctx.clearException();
    }

    // %Function.prototype% is callable through its own record.
    const function_proto = global.cachedFunctionProto(js.runtime) orelse return error.TestUnexpectedResult;
    const result = try call_main(ctx, global, undef, function_proto.value(), &.{core.JSValue.int32(7)});
    try std.testing.expect(result.is(.undefined_value));
}

fn nativeMinorGc(ctx: *core.JSContext, _: core.JSValue, _: []const core.JSValue) core.errors.HostError!core.JSValue {
    // Precise roots only: conservative residue of the caller's native frames
    // must not mask a missing barrier.
    _ = core.gc_trace_stw.collectMinor(ctx.runtime, .declared_only) catch return error.OutOfMemory;
    return core.JSValue.undefinedValue();
}

test "open closure cell writes into a parked frame survive later minors" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    // A freed young cell can still read correctly in a non-moving heap; the
    // collector's own audit reports a live owner with an unremembered edge.
    const saved_forensics = core.gc.forensics;
    defer core.gc.forensics = saved_forensics;
    core.gc.forensics.audit = .fatal;
    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    const minor = try testNativeCallback(js.context, "minorGc", nativeMinorGc);
    try global.defineOwnProperty(js.runtime, try js.runtime.internAtom("minorGc"), core.Descriptor.data(minor, .all));
    // Each write goes through a closure cell that is still open on a parked
    // generator / async frame. The first minor promotes the frame owner and
    // the cell; the value written afterwards is young and reachable only
    // through the parked frame slot.
    const result = try js.evalWithOptions(
        \\(function () {
        \\    function* g() { let x = null; yield (v) => { x = v; }; yield x; }
        \\    const it = g();
        \\    const set = it.next().value;
        \\    minorGc();
        \\    set({ tag: 'generator' });
        \\    minorGc();
        \\    for (let i = 0; i < 2000; i++) ({ filler: i });
        \\    minorGc();
        \\    const out = [it.next().value.tag];
        \\    function* h(a) { yield () => { arguments[0] = { tag: 'arguments' }; }; yield a; }
        \\    const it2 = h(null);
        \\    const set2 = it2.next().value;
        \\    minorGc();
        \\    set2();
        \\    minorGc();
        \\    for (let i = 0; i < 2000; i++) ({ filler: i });
        \\    minorGc();
        \\    out.push(it2.next().value.tag);
        \\    return out.join(',');
        \\})()
    , .{ .filename = "<repl>" });
    try helpers.expectStringValueBytes(result, "generator,arguments");
}

test "child realm lexical environment survives minors after the realm ages" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const saved_forensics = core.gc.forensics;
    defer core.gc.forensics = saved_forensics;
    core.gc.forensics.audit = .fatal;
    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    const minor = try testNativeCallback(js.context, "minorGc", nativeMinorGc);
    try global.defineOwnProperty(js.runtime, try js.runtime.internAtom("minorGc"), core.Descriptor.data(minor, .all));
    // The child realm is reachable only through the heap, so it is not
    // re-scanned as a root: its first global lexical environment is created
    // after the realm is old.
    const result = try js.evalWithOptions(
        \\(function () {
        \\    var other = $262.createRealm();
        \\    minorGc();
        \\    other.evalScript("let x = { tag: 'realm' };");
        \\    minorGc();
        \\    for (let i = 0; i < 2000; i++) ({ filler: i });
        \\    minorGc();
        \\    return other.evalScript("x.tag");
        \\})()
    , .{ .filename = "<repl>" });
    try helpers.expectStringValueBytes(result, "realm");
}

test "host print re-reads collection and array storage after nested JS" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    const function_value = try core.function.nativeFunction(js.context, "hostPrint", 1);
    const function_object = try core.Object.expect(function_value);
    function_object.hostFunctionKindSlot().* = core.host_function.ids.output;
    function_object.installNativeEntry(&@import("zjs_host").output.output_host_entry);
    try global.defineOwnProperty(js.runtime, try js.runtime.internAtom("hostPrint"), core.Descriptor.data(function_value, .all));

    var output_buffer: [16 * 1024]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    // Printing the Error runs Error.prepareStackTrace, which grows the Map
    // (freeing its entry array) and the Array while their loops are live.
    _ = try js.evalWithOptions(
        \\var m = new Map(), a = [], keep = [];
        \\Error.prepareStackTrace = function () {
        \\    for (var i = 0; i < 100; i++) { m.set(i, i); a.push(i); }
        \\    for (var k = 0; k < 200; k++) { var mm = new Map(); for (var j = 0; j < 8; j++) mm.set("EVIL" + j, 7); keep.push(mm); }
        \\    return "trace";
        \\};
        \\m.set("a", new Error("y")); m.set("b", "old"); m.set("c", "old2");
        \\hostPrint(m);
        \\a.length = 0;
        \\a.push(new Error("z"), "tail1", "tail2");
        \\hostPrint(a);
    , .{ .output = &output });
    const text = output.buffered();
    errdefer std.debug.print("host print output:\n{s}\n", .{text});
    try std.testing.expect(std.mem.indexOf(u8, text, "EVIL") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"b\" => \"old\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"tail1\"") != null);
}

test "array length shrink survives shape compaction mid-deletion" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    // Seven tombstones sit below the index properties, so the deletions made
    // by the shrink cross the compaction threshold and drop the shape's count
    // (and capacity) below the loop cursor.
    const result = try js.evalWithOptions(
        \\(function () {
        \\    var a = [];
        \\    for (var i = 0; i < 7; i++) a["x" + i] = i;
        \\    for (var i = 0; i < 7; i++) delete a["x" + i];
        \\    for (var i = 0; i < 20; i++) Object.defineProperty(a, i, { value: i, writable: true, enumerable: false, configurable: true });
        \\    a.length = 2;
        \\    return a.length + ":" + Object.getOwnPropertyNames(a).join();
        \\})()
    , .{ .filename = "<repl>" });
    try helpers.expectStringValueBytes(result, "2:0,1,length");
}

test "a retired frame's pending call window is not traced after its Stack slot is reused" {
    const saved_forensics = core.gc.forensics;
    defer core.gc.forensics = saved_forensics;
    for ([_]i32{ 4, 8, 16 }) |cadence| {
        core.gc.forensics.stress_cadence = cadence;
        var js = try helpers.TestEngine.init(std.testing.allocator);
        defer js.deinit();
        // The minimized script ends by throwing; only the collector's walk
        // over the interpreter state is under test.
        _ = js.evalWithOptions(@embedFile("../fixtures/gc/pending-call-window.js"), .{ .filename = "pending-call-window.js" }) catch |err| {
            if (err != error.JSException) return err;
        };
    }
}

test "unhandled rejection entries of an aged child realm survive minors" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const saved_forensics = core.gc.forensics;
    defer core.gc.forensics = saved_forensics;
    core.gc.forensics.audit = .fatal;
    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    _ = try js.evalWithOptions("globalThis.otherGlobal = $262.createRealm().global;", .{ .filename = "<repl>" });
    const other_global = helpers.objectFromValue(try global.getProperty(try js.runtime.internAtom("otherGlobal")));
    const other = js.runtime.contexts.forGlobal(other_global, .include_constructing).?;
    other.setTrackUnhandledRejections(true);
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    // The promise slot is held only by the realm's rejection list.
    const promise = try core.Object.createPlainObject(js.runtime, null);
    const promise_header = promise.gcHeader();
    other.recordUnhandledPromiseRejection(promise.value(), core.JSValue.int32(1));
    _ = try core.gc_trace_stw.collectMinor(js.runtime, .declared_only);
    try std.testing.expect(js.runtime.gc.containsHeader(promise_header));
    other.clearUnhandledRejection();
}

test "constructor slow path keeps five or more popped arguments rooted across its interrupt poll" {
    const saved_forensics = core.gc.forensics;
    defer core.gc.forensics = saved_forensics;
    // Past four arguments the popped operands live in a native heap buffer
    // the stack scan cannot see; the construct path polls (and, under stress,
    // collects) before the callee roots them. Poisoned valueOf must surface
    // its own error, not a TypeError from a reclaimed argument.
    for ([_]i32{ 2, 3, 4, 5, 6, 8 }) |cadence| {
        core.gc.forensics.stress_cadence = cadence;
        var js = try helpers.TestEngine.init(std.testing.allocator);
        defer js.deinit();
        const result = try js.evalWithOptions(
            \\(function () {
            \\    function P(v) { this.value = v; this.valueOf = function () { throw new RangeError("poison"); }; this.toString = function () {}; }
            \\    let out = "";
            \\    for (let n = 0; n < 7; n++) {
            \\        try {
            \\            if (n === 0) new Date(new P(1), new P(2), new P(3), new P(4), new P(5), new P(6), new P(7));
            \\            if (n === 1) new Date(1, new P(2), new P(3), new P(4), new P(5), new P(6), new P(7));
            \\            if (n === 2) new Date(1, 2, new P(3), new P(4), new P(5), new P(6), new P(7));
            \\            if (n === 3) new Date(1, 2, 3, new P(4), new P(5), new P(6), new P(7));
            \\            if (n === 4) new Date(1, 2, 3, 4, new P(5), new P(6), new P(7));
            \\            if (n === 5) new Date(1, 2, 3, 4, 5, new P(6), new P(7));
            \\            if (n === 6) new Date(1, 2, 3, 4, 5, 6, new P(7));
            \\        } catch (e) { out += e instanceof RangeError ? "r" : "x"; }
            \\    }
            \\    return out;
            \\})()
        , .{ .filename = "<repl>" });
        try helpers.expectStringValueBytes(result, "rrrrrrr");
    }
}

test "sort gather phases keep read values rooted across getters traps and BigInt reads" {
    const saved_forensics = core.gc.forensics;
    defer core.gc.forensics = saved_forensics;
    // `null` runs without stress: the generic sort already lost values to an
    // ordinary allocation-triggered collection.
    for ([_]?i32{ null, 2, 16 }) |cadence| {
        core.gc.forensics.stress_cadence = cadence;
        var js = try helpers.TestEngine.init(std.testing.allocator);
        defer js.deinit();
        const result = try js.evalWithOptions(
            \\(function () {
            \\    function check(arr, n, key) { for (let i = 0; i < n; i++) if (key(arr[i]) !== i) return "bad" + i; return "ok"; }
            \\    const t = new BigInt64Array(256).map((_, i) => BigInt(255 - i) << 52n);
            \\    const typed = check(t.toSorted((a, b) => { new Array(16); return a < b ? -1 : a > b ? 1 : 0; }), 256, (v) => Number(v >> 52n));
            \\    function source() {
            \\        const store = [];
            \\        return { store, proxy: new Proxy({ length: 200 }, {
            \\            get(t, k) { if (k === "length") return 200; const i = +k; return store[i] !== undefined ? store[i] : { v: 199 - i, pad: new Array(8) }; },
            \\            set(t, k, v) { store[+k] = v; return true; },
            \\            has() { return true; },
            \\        }) };
            \\    }
            \\    const s = source();
            \\    Array.prototype.sort.call(s.proxy, (a, b) => a.v - b.v);
            \\    const generic = check(s.store, 200, (o) => o.v);
            \\    const copied = check(Array.prototype.toSorted.call(source().proxy, (a, b) => a.v - b.v), 200, (o) => o.v);
            \\    return typed + "," + generic + "," + copied;
            \\})()
        , .{ .filename = "<repl>" });
        try helpers.expectStringValueBytes(result, "ok,ok,ok");
    }
}

/// Runs exactly one major collection at the `target`-th allocation charged
/// after installation. Sweeping `target` over a code path puts a lone
/// collection at every point of it, so an owner ages right before each store
/// while nothing afterwards re-marks the young children; a minor at the end
/// then finds any store that skipped its barrier.
const SingleMajorProbe = struct {
    rt: *core.JSRuntime,
    target: usize,
    count: usize = 0,
    fired: bool = false,

    fn trigger(context: ?*anyopaque, size: usize) void {
        _ = size;
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.count += 1;
        if (self.count != self.target) return;
        _ = self.rt.collectFull() catch {};
        self.fired = true;
    }
};

/// Evaluate `source` once per allocation index (every `stride`-th) with a
/// single major at that index and the minor audit fatal. `source` must call
/// `minorGc()` last and store `expected` in `globalThis.sweepResult`. Stops
/// once an index lies past the path.
fn sweepSingleMajor(source: []const u8, mode: core.EvalMode, expected: i32, stride: usize) !void {
    const saved_forensics = core.gc.forensics;
    defer core.gc.forensics = saved_forensics;
    core.gc.forensics.audit = .fatal;
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const global = try engine.exec.zjs_vm.contextGlobal(js.context);
    const minor = try testNativeCallback(js.context, "minorGc", nativeMinorGc);
    try global.defineOwnProperty(js.runtime, try js.runtime.internAtom("minorGc"), core.Descriptor.data(minor, .all));
    var target: usize = 1;
    while (true) : (target += stride) {
        var probe = SingleMajorProbe{ .rt = js.runtime, .target = target };
        const saved_fn = js.runtime.gc.heap_budget.installProbe(.{ .run = SingleMajorProbe.trigger, .context = &probe });
        const filename = try std.fmt.allocPrint(std.testing.allocator, "sweep-{d}.mjs", .{target});
        defer std.testing.allocator.free(filename);
        const evaluated = js.evalWithOptions(source, .{ .filename = filename, .mode = mode });
        js.runtime.gc.heap_budget.restoreProbe(saved_fn);
        const completion = evaluated catch |err| {
            std.debug.print("sweep target {d}: eval error {s} exc={}\n", .{ target, @errorName(err), js.context.hasException() });
            return err;
        };
        _ = completion;
        const value = try js.evalWithOptions("globalThis.sweepResult", .{ .filename = "<repl>" });
        errdefer std.debug.print("sweep target {d}: sweepResult bits {x} number {?d}\n", .{ target, value.bits, value.asNumber() });
        try std.testing.expectEqual(@as(?i32, expected), value.as(.int));
        if (!probe.fired) break;
    }
}

test "closure capture fill remembers its function when a collection lands inside the fill" {
    try sweepSingleMajor(
        \\(function () {
        \\    function outer() {
        \\        let a = {v: 1}, b = {v: 2}, c = {v: 3}, d = {v: 4}, e = {v: 5}, f = {v: 6}, g = {v: 7}, h = {v: 8};
        \\        return function () { return a.v + b.v + c.v + d.v + e.v + f.v + g.v + h.v; };
        \\    }
        \\    const closure = outer();
        \\    minorGc();
        \\    globalThis.sweepResult = closure();
        \\})();
    , .script, 36, 1);
}

test "module capture and export cells linked after the module function aged survive a minor" {
    try sweepSingleMajor(
        \\let a = { v: 1 };
        \\export let b = { v: 2 };
        \\function sum() { return a.v + b.v; }
        \\minorGc();
        \\globalThis.sweepResult = sum();
    , .module, 3, 1);
}

test "child realm bootstrap fields survive a collection at any point of the bootstrap" {
    try sweepSingleMajor(
        \\(function () {
        \\    const other = $262.createRealm();
        \\    minorGc();
        \\    globalThis.sweepResult = other.evalScript("typeof eval === 'function' && typeof Object === 'function' ? 1 : 0");
        \\})();
    , .script, 1, 16);
}

test "Atomics index and size conversions follow ToIndex and ToIntegerOrInfinity" {
    try helpers.expectPrints(
        \\const ia = new Int32Array(new SharedArrayBuffer(16));
        \\for (const i of [1e300, -1, 2 ** 53, 4]) {
        \\  try { Atomics.load(ia, i); } catch (e) { print(e.name, e.message); }
        \\}
        \\print(Atomics.isLockFree(4294967300), Atomics.isLockFree(-4294967292), Atomics.isLockFree(4.5));
    ,
        \\RangeError invalid array index
        \\RangeError invalid array index
        \\RangeError invalid array index
        \\RangeError out-of-bound access
        \\false false true
        \\
    );
}

test "Date.prototype.toJSON invokes toISOString on ToObject(this)" {
    try helpers.expectPrintsFresh(
        \\Number.prototype.toISOString = function () { "use strict"; return typeof this; };
        \\print(Date.prototype.toJSON.call(5));
        \\delete Number.prototype.toISOString;
        \\try { Date.prototype.toJSON.call(null); } catch (e) { print(e.name, e.message); }
    ,
        \\object
        \\TypeError cannot convert to object
        \\
    );
}

test "RegExp called as a function compares pattern.constructor with the active function" {
    try helpers.expectPrints(
        \\const R = RegExp, r = /a/g;
        \\globalThis.RegExp = function () {};
        \\print(R(r) === r, R(r, "i") === r);
        \\globalThis.RegExp = R;
    ,
        \\true false
        \\
    );
}

test "Map.prototype.getOrInsertComputed keeps the position of a key the callback inserted" {
    try helpers.expectPrints(
        \\const m = new Map([["a", 1]]);
        \\print(m.getOrInsertComputed("b", () => { m.set("b", 2); m.set("c", 3); return 9; }));
        \\print([...m].join(";"));
        \\const k = {}, w = new WeakMap();
        \\print(w.getOrInsertComputed(k, () => { w.set(k, 1); return 5; }), w.get(k));
    ,
        \\9
        \\a,1;b,9;c,3
        \\5 5
        \\
    );
}

test "Set methods read size observably from a native Set argument" {
    try helpers.expectPrints(
        \\const a = new Set([1, 2]), b = new Set([2, 3]);
        \\let reads = 0;
        \\Object.defineProperty(b, "size", { get() { reads++; return 2; } });
        \\print([...a.union(b)].join(), reads);
        \\try { a.union({ size: -1, has() {}, keys() {} }); } catch (e) { print(e.name, e.message); }
    ,
        \\1,2,3 1
        \\RangeError .size must be positive
        \\
    );
}

test "constructor-only builtins called without new throw a TypeError with a message" {
    try helpers.expectPrints(
        \\for (const f of [Map, Promise, Proxy, ArrayBuffer, SharedArrayBuffer, DataView, Int8Array, WeakRef]) {
        \\  try { f(); } catch (e) { print(f.name, e.name, e.message); }
        \\}
    ,
        \\Map TypeError must be called with new
        \\Promise TypeError must be called with new
        \\Proxy TypeError must be called with new
        \\ArrayBuffer TypeError must be called with new
        \\SharedArrayBuffer TypeError must be called with new
        \\DataView TypeError must be called with new
        \\Int8Array TypeError must be called with new
        \\WeakRef TypeError must be called with new
        \\
    );
}

test "Atomics argument validation throws TypeErrors with messages" {
    try helpers.expectPrints(
        \\const cases = [
        \\  () => Atomics.pause(1.5),
        \\  () => Atomics.load({}, 0),
        \\  () => Atomics.add(new Float64Array(4), 0, 1),
        \\  () => Atomics.wait(new Int32Array(4), 0, 0, 0),
        \\  () => { const b = new ArrayBuffer(8), t = new Int32Array(b); b.transfer(); Atomics.load(t, 0); },
        \\  () => Atomics.store(new BigInt64Array(8), 0, 1),
        \\];
        \\for (const f of cases) { try { f(); } catch (e) { print(e.name, e.message); } }
    ,
        \\TypeError not an integral number
        \\TypeError integer TypedArray expected
        \\TypeError integer TypedArray expected
        \\TypeError not a SharedArrayBuffer TypedArray
        \\TypeError ArrayBuffer is detached
        \\TypeError cannot convert to BigInt
        \\
    );
}

test "Iterator take and drop limits follow ToIntegerOrInfinity" {
    try helpers.expectPrints(
        \\function* g() { yield 1; yield 2; yield 3; }
        \\print([...g().take(1e300)].join(), [...g().take(1.9)].join(), [...g().drop(1e300)].length);
        \\for (const v of [-Infinity, -1, NaN]) {
        \\  try { g().drop(v); } catch (e) { print(e.name, e.message); }
        \\}
    ,
        \\1,2,3 1 0
        \\RangeError must be positive
        \\RangeError must be positive
        \\RangeError must be positive
        \\
    );
}

test "Array.prototype.sort sets every index even when an element does not move" {
    try helpers.expectPrints(
        \\const a = [3, 2, 1, 5, 4]; a.sort((x, y) => { a.length = 1; return x - y; }); print(JSON.stringify(a));
        \\const b = [2, 1, 3]; b.sort((x, y) => { b[2] = 99; return x - y; }); print(JSON.stringify(b));
        \\const log = []; new Proxy([1, 2], { set(t, k, v) { log.push(k); t[k] = v; return true; } }).sort(); print(log.join());
        \\try { Object.freeze([1, 2]).sort(); } catch (e) { print(e.name); }
    ,
        \\[1,2,3,4,5]
        \\[1,2,3]
        \\0,1
        \\TypeError
        \\
    );
}

test "Array element writes go through [[Set]] and primitive receivers read their length" {
    // push/unshift on a non-extensible array whose prototype is a Proxy or a
    // TypedArray: the prototype's [[Set]] decides (OrdinarySet step 2.b), so
    // no TypeError; sort/reverse on a Number read LengthOfArrayLike.
    try helpers.expectPrintsFresh(
        \\const typed = Object.preventExtensions(Object.setPrototypeOf([], new Int8Array(0)));
        \\print(Array.prototype.push.call(typed, 5), typed.length, Object.keys(typed).length);
        \\const log = [];
        \\const proxied = Object.preventExtensions(Object.setPrototypeOf([1], new Proxy(Array.prototype, { set(t, k) { log.push(k); return true; } })));
        \\print(proxied.push(5), log.join(), proxied.length);
        \\try { Object.seal([1]).push(2); } catch (e) { print(e.name); }
        \\try { Object.preventExtensions([1]).unshift(2); } catch (e) { print(e.name); }
        \\Object.defineProperty(Number.prototype, "length", { get() { log.push("len"); return 2; }, configurable: true });
        \\Number.prototype[0] = "b"; Number.prototype[1] = "a";
        \\log.length = 0;
        \\const sorted = Array.prototype.sort.call(5);
        \\print(log.join(), Object.getOwnPropertyNames(sorted).join(), sorted[0]);
        \\print(Object.getOwnPropertyNames(Array.prototype.reverse.call(5)).join());
    ,
        \\1 1 0
        \\2 1 2
        \\TypeError
        \\TypeError
        \\len 0,1 a
        \\0,1
        \\
    );
}

test "Array.prototype.concat walks sparse sources and only its length Set throws RangeError" {
    // A species result that is not an Array takes indices past 2^32 - 1; an
    // Array rejects the final length. Both finish at once over a sparse source.
    try helpers.expectPrints(
        \\const source = { length: 2 ** 32 + 2, [Symbol.isConcatSpreadable]: true, 0: "a", [2 ** 32 + 1]: "z" };
        \\const receiver = [];
        \\receiver.constructor = { [Symbol.species]: function () { return {}; } };
        \\const out = receiver.concat(source);
        \\print(out.length, out[0], out[2 ** 32 + 1], Object.keys(out).length);
        \\const big = []; big.length = 2 ** 32 - 1; big[5] = "x";
        \\try { big.concat([1]); } catch (e) { print(e.name); }
        \\const sparse = []; sparse.length = 3e6; sparse[2e6] = 1;
        \\const joined = sparse.concat([2]);
        \\print(joined.length, joined[2e6], joined[3e6], Object.keys(joined).length);
    ,
        \\4294967298 a z 3
        \\RangeError
        \\3000001 1 2 2
        \\
    );
}

test "generic Array methods read a TypedArray's length through Get" {
    // LengthOfArrayLike is Get(O, "length"), which an own property shadows;
    // only the %TypedArray%.prototype methods use the internal length.
    try helpers.expectPrints(
        \\const make = () => Object.defineProperty(new Int8Array([1, 2, 3, 4]), "length", { value: 2 });
        \\const seen = [];
        \\Array.prototype.forEach.call(make(), x => seen.push(x));
        \\print(seen.join(), Array.prototype.join.call(make()), Array.prototype.indexOf.call(make(), 3), Array.prototype.at.call(make(), -1));
        \\print(Array.from(Array.prototype.reverse.call(make())).join(), Array.from(Array.prototype.fill.call(make(), 7)).join());
        \\print(Array.prototype.reduce.call(make(), (a, b) => a + b), Array.prototype.map.call(make(), x => x * 2).join());
        \\print(make().join(), Int8Array.prototype.indexOf.call(make(), 3));
    ,
        \\1,2 1,2 -1 2
        \\2,1,3,4 7,7,3,4
        \\3 2,4
        \\1,2,3,4 2
        \\
    );
}

test "dense Array concat copies blocks and keeps the generic path for everything else" {
    // Rewrites intrinsic prototypes, so it runs on its own engine.
    try helpers.expectPrintsFresh(
        \\print([1,2].concat([3,4],5,[[6]],[]).join("|"), [].concat().length, JSON.stringify([1,,3].concat([,5])));
        \\const spreadable = {length: 2, 0: "a", 1: "b", [Symbol.isConcatSpreadable]: true};
        \\const opaque = [7, 8]; opaque[Symbol.isConcatSpreadable] = false;
        \\print([0].concat(spreadable, "z").join(), [0].concat(opaque).length, [0].concat(opaque)[1] === opaque);
        \\class Sub extends Array {} const derived = new Sub(1, 2).concat([3]);
        \\print(derived instanceof Sub, derived.join(), Object.freeze([1]).concat([2]).join());
        \\const big = []; for (let i = 0; i < 1000; i++) big.push(i);
        \\const tripled = big.concat(big, big); print(tripled.length, tripled[2999], tripled[1000]);
        \\const self = [1, 2]; print(self.concat(self).join());
        \\const holey = [1, 2, 3]; holey.length = 5; print(JSON.stringify(holey.concat([9])));
        \\const getter = [1, 2]; Object.defineProperty(getter, 0, {get() { return "G"; }}); print([0].concat(getter).join());
        \\Array.prototype[1] = "P"; print([].concat([1, , 3]).join(), [].concat([1, , 3]).hasOwnProperty(1)); delete Array.prototype[1];
        \\const grown = [1, 2, 3].concat([4, 5]); grown.push(6); grown[10] = 1; print(grown.length, grown.join());
        \\const odd = [1]; odd.constructor = {[Symbol.species]: function () { return {length: 0, weird: true}; }};
        \\const species = odd.concat([2, 3]); print(species.weird, species.length, species[2]);
    ,
        \\1|2|3|4|5|6 0 [1,null,3,null,5]
        \\0,a,b,z 2 true
        \\true 1,2,3 1,2
        \\3000 999 0
        \\1,2,1,2
        \\[1,2,3,null,null,9]
        \\0,G,2
        \\1,P,3 true
        \\11 1,2,3,4,5,6,,,,,1
        \\true 3 3
        \\
    );
}

test "Object.assign takes the plain copy only when no setter or read-only slot can intercept" {
    try helpers.expectPrints(
        \\const target = {a: 1}; Object.assign(target, {b: 2, a: 3}, {c: 4}); print(JSON.stringify(target));
        \\const log = []; const viaSetter = Object.create({set x(v) { log.push("set" + v); }});
        \\Object.assign(viaSetter, {x: 1, y: 2}); print(log.join(), Object.keys(viaSetter).join());
        \\try { Object.assign(Object.freeze({q: 1}), {q: 2}); } catch (e) { print(e.constructor.name); }
        \\const readOnly = {}; Object.defineProperty(readOnly, "k", {value: 1, writable: false, enumerable: true, configurable: true});
        \\try { Object.assign(readOnly, {k: 2}); } catch (e) { print(e.constructor.name); }
        \\try { Object.assign(Object.create(Object.freeze({z: 1})), {z: 2}); print("no error"); } catch (e) { print(e.constructor.name); }
        \\const proto = Object.assign({}, {__proto__: null, a: 1}, JSON.parse('{"__proto__":{"inherited":1}}'));
        \\print(proto.inherited, Object.keys(proto).join());
        \\print(JSON.stringify(Object.assign({}, "ab", [7], null, {get g() { return 5; }}, {[Symbol.iterator]: 1, 1: 2})));
        \\function F() {} F.prototype.p = 1; const instance = new F(); Object.assign(instance, {p: 2, w: 3});
        \\print(instance.p, instance.hasOwnProperty("p"), Object.assign([1, 2], {length: 1}).length);
        \\try { Object.assign(Object.preventExtensions({}), {a: 1}); } catch (e) { print(e.constructor.name); }
        \\const same = {a: 1}; print(Object.assign(same, same) === same);
    ,
        \\{"a":3,"b":2,"c":4}
        \\set1 y
        \\TypeError
        \\TypeError
        \\TypeError
        \\1 a
        \\{"0":7,"1":2,"g":5}
        \\2 true 1
        \\TypeError
        \\true
        \\
    );
}

test "strict-equality searches compare strings by code unit" {
    try helpers.expectPrints(
        \\const flat = "abc", built = "ab" + String.fromCharCode(99), wide = "abĀ", wideBuilt = "ab" + "Ā";
        \\const list = [flat, wide, "x".repeat(3), "\ud800", "\udc00"];
        \\print(list.indexOf(built), list.indexOf(wideBuilt), list.indexOf("xx" + "x"), list.lastIndexOf("abd"));
        \\print(list.indexOf("\udc00"), list.lastIndexOf("\ud800"), ["é"].indexOf("é"), ["é"].indexOf("e"), ["abĀ"].indexOf("abÿ"));
        \\let rope = "foo"; for (let i = 0; i < 5; i++) rope += "-bar" + i;
        \\print([rope].indexOf("foo-bar0-bar1-bar2-bar3-bar4"), [rope].indexOf("foo-bar0-bar1-bar2-bar3-bar5"), [rope].includes(rope + ""));
    ,
        \\0 1 2 -1
        \\4 3 0 -1 -1
        \\0 -1 true
        \\
    );
}

test "substring, slice and substr agree between the integer path and the coercing path" {
    try helpers.expectPrints(
        \\const strings = ["hello world", "", "a", "héllo ☃ wörld"];
        \\const indices = [undefined, 0, 1, -1, 3, -3, 100, -100, 2147483647, -2147483648];
        \\let checked = 0, mismatched = 0;
        \\for (const s of strings) for (const a of indices) for (const b of indices) {
        \\  const boxedA = a === undefined ? a : {valueOf() { return a; }}, boxedB = b === undefined ? b : {valueOf() { return b; }};
        \\  checked++;
        \\  if (s.substring(a, b) !== s.substring(boxedA, boxedB) || s.slice(a, b) !== s.slice(boxedA, boxedB) || s.substr(a, b) !== s.substr(boxedA, boxedB)) mismatched++;
        \\}
        \\print(checked, mismatched);
        \\print("hello".substring(1, 3), "hello".slice(-3, -1), "hello".substr(-3, 2), "hello".slice(3, 1) === "", "hello".substring(3, 1), "hello".substr(1));
        \\print(String.prototype.slice.call(12345, 1, 3), "abc".slice(1, 2, 3), "abc".slice(1.5, 2.5), "abc".substring("1"), "abc".substr(1, "1"));
        \\let rope = "ab"; for (let i = 0; i < 4; i++) rope += "cd" + i; print(rope.slice(1, 7), rope.substr(-3), rope.substring(20, 2));
    ,
        \\400 0
        \\el ll ll true el ello
        \\23 b b bc b
        \\bcd0cd cd3 cd0cd1cd2cd3
        \\
    );
}

test "localeCompare orders Latin-1 strings without normalizing" {
    try helpers.expectPrints(
        \\const words = ["a", "b", "A", "", "ab", "aB", "é", "e", "z", "Z", "ä", "ÿ", "10", "9", "résumé", "resume"];
        \\// A leading non-Latin-1 unit keeps the same order and forces the normalizing path.
        \\let compared = 0, disagreements = 0; const signs = [];
        \\for (const x of words) for (const y of words) {
        \\  const direct = x.localeCompare(y), normalized = ("Ā" + x).localeCompare("Ā" + y);
        \\  compared++; if (direct !== normalized) disagreements++; signs.push(direct + 1);
        \\}
        \\print(compared, disagreements, signs.slice(0, 32).join(""));
        \\print("a".localeCompare(), "undefined".localeCompare(), "1".localeCompare(1), String.prototype.localeCompare.call(5, "5"));
        \\print("é".localeCompare("é"), "é".localeCompare("é"), "Ā".localeCompare("ÿ"));
        \\let rope = "foo"; for (let i = 0; i < 4; i++) rope += "-bar" + i;
        \\print(rope.localeCompare("foo-bar0-bar1-bar2-bar3"), rope.localeCompare("foo-bar0-bar1-bar2-bar4"), ["b", "a", "C", "é", "e", "Z"].sort((x, y) => x.localeCompare(y)).join(""));
    ,
        \\256 0 10220000020022002122220002002200
        \\-1 0 0 0
        \\0 0 1
        \\0 -1 CZabeé
        \\
    );
}

test "global match on a standard RegExp matches the exec loop" {
    try helpers.expectPrints(
        \\function m(s, re) { const found = s.match(re); return JSON.stringify(found) + "@" + re.lastIndex; }
        \\print(m("a1b22c333d4444", /\d+/g), m("abc", /x/g), m("", /x*/g), m("abc", /x*/g), m("aaa", /a*?/g));
        \\print(m("a😀b", /(?:)/gu), m("a😀b", /(?:)/g), m("a\ud83d", /(?:)/gu));
        \\print(m("Hello World", /(o)(.)?/g), [RegExp.$1, RegExp.$2, RegExp.lastMatch, RegExp.leftContext, RegExp.rightContext].join("|"));
        \\print(m("x1y2", /(\d)/gy), m("11x", /\d/gy), m("ÀÉ à", /[à-é]/gi), m("line1\nline2", /^\w+$/gm), m("ab", /(?<n>a)|b/g));
        \\const moved = /a/g; moved.lastIndex = 5; print(m("aaa", moved));
        \\const noExec = /a/g; noExec.exec = function () { return null; }; print(m("aaa", noExec));
        \\let calls = 0; const fakeExec = /a/g; fakeExec.exec = function () { return calls++ < 2 ? ["z"] : null; }; print(m("aaa", fakeExec));
        \\const frozen = /a/g; Object.defineProperty(frozen, "lastIndex", {writable: false});
        \\try { print(m("aaa", frozen)); } catch (e) { print(e.constructor.name); }
        \\const notGlobal = /a/g; Object.defineProperty(notGlobal, "global", {get() { return false; }}); print(m("aaa", notGlobal));
        \\class Upper extends RegExp { exec(s) { const r = super.exec(s); if (r) r[0] = r[0].toUpperCase(); return r; } } print(m("abab", new Upper("a", "g")));
        \\let rope = "foo"; for (let i = 0; i < 5; i++) rope += "-bar" + i; print(m(rope, /bar\d/g));
    ,
        \\["1","22","333","4444"]@0 null@0 [""]@0 ["","","",""]@0 ["","","",""]@0
        \\["","","",""]@0 ["","","","",""]@0 ["","",""]@0
        \\["o ","or"]@0 o|r|or|Hello W|ld
        \\null@0 ["1","1"]@0 ["À","É","à"]@0 ["line1","line2"]@0 ["a","b"]@0
        \\["a","a","a"]@0
        \\null@0
        \\["z","z"]@0
        \\TypeError
        \\["a"]@1
        \\["A","A"]@0
        \\["bar0","bar1","bar2","bar3","bar4"]@0
        \\
    );
}

test "split fills a dense result array" {
    try helpers.expectPrints(
        \\print(JSON.stringify(["a,b,,c".split(","), "abc".split(""), "a1b2c3".split(/\d/), "x".split("x"), "one two".split(" ", 1), "".split(","), "abc".split("", 2)]));
        \\const parts = "a b".split(" "); parts.push("z"); parts[5] = 1; print(parts.length, parts.join(), Array.isArray(parts));
    ,
        \\[["a","b","","c"],["a","b","c"],["a","b","c",""],["",""],["one"],[""],["a","b"]]
        \\6 a,b,z,,,1 true
        \\
    );
}

test "in-place shape edits leave sibling layouts alone" {
    try helpers.expectPrints(
        \\const frozen = Object.freeze({a: 1, b: 2}); frozen.a = 5;
        \\print(frozen.a, Object.isFrozen(frozen), JSON.stringify(Object.getOwnPropertyDescriptor(frozen, "a")));
        \\const sealed = Object.seal({a: 1}); sealed.a = 2; delete sealed.a; sealed.z = 1; print(sealed.a, sealed.z, Object.isSealed(sealed), Object.isFrozen(sealed));
        \\const x1 = {a: 1, b: 2}, x2 = {a: 1, b: 2}; Object.freeze(x1); x2.a = 9; x2.c = 3; print(x1.a, x2.a, x2.c, Object.isFrozen(x2));
        \\const y1 = {k: 1}; Object.defineProperty(y1, "k", {writable: false}); const y2 = {k: 1}; y2.k = 2; print(y1.k, y2.k);
        \\Object.defineProperty(y2, "k", {get() { return 7; }, configurable: true}); print(y2.k, {k: 1}.k);
        \\const d1 = {a: 1, b: 2, c: 3}; delete d1.b; const d2 = {a: 1, b: 2, c: 3}; print(Object.keys(d1).join(), Object.keys(d2).join()); d1.b = 4; print(Object.keys(d1).join());
        \\function P() { this.q = 1; this.w = 2; } const f1 = Object.freeze(new P()), f2 = new P(); f2.q = 5; f2.e = 1; print(f1.q, f2.q, f2.e);
        \\class C { constructor() { this.m = 1; Object.freeze(this); } } const c1 = new C(), c2 = new C(); print(Object.isFrozen(c1), Object.isFrozen(c2), c2.m);
        \\let total = 0; for (let i = 0; i < 20000; i++) { const t = Object.freeze({a: i, b: i}); total += t.a; const u = {a: i, b: i}; u.a++; total += u.a; } print(total);
    ,
        \\1 true {"value":1,"writable":false,"enumerable":true,"configurable":false}
        \\2 undefined true false
        \\1 9 3 false
        \\1 2
        \\7 1
        \\a,c a,b,c
        \\a,c,b
        \\1 5 1
        \\true true 1
        \\400000000
        \\
    );
}

test "string searches and trims agree between the direct path and the coercing path" {
    try helpers.expectPrints(
        \\const strings = ["the quick brown fox", "", "a", "héllo ☃ wörld", "ab".repeat(5)];
        \\const needles = ["", "the", "fox", "o", "quick ", "☃", "ö", "abab", "x", "the quick brown fox!"];
        \\const positions = [undefined, 0, 1, -1, 4, 100, -100];
        \\let checked = 0, mismatched = 0;
        \\for (const s of strings) for (const n of needles) for (const p of positions) {
        \\  const boxedN = {toString() { return n; }}, boxedP = p === undefined ? p : {valueOf() { return p; }};
        \\  checked++;
        \\  if (s.indexOf(n, p) !== s.indexOf(boxedN, boxedP) || s.lastIndexOf(n, p) !== s.lastIndexOf(boxedN, boxedP) || s.includes(n, p) !== s.includes(boxedN, boxedP) ||
        \\      s.startsWith(n, p) !== s.startsWith(boxedN, boxedP) || s.endsWith(n, p) !== s.endsWith(boxedN, boxedP)) mismatched++;
        \\}
        \\print(checked, mismatched);
        \\const s = "the quick brown fox";
        \\print(s.indexOf("quick"), s.includes("brown"), s.startsWith("the"), s.endsWith("fox"), s.lastIndexOf("o"), s.indexOf(), s.includes(undefined), "undefined".includes(), s.indexOf("q", "2"), s.startsWith("quick", 4.7));
        \\for (const attempt of [() => s.includes(/x/), () => s.startsWith(/x/), () => s.endsWith(/x/)]) { try { attempt(); } catch (e) { print(e.constructor.name); } }
        \\print(String.prototype.indexOf.call(12345, "3"), String.prototype.includes.call(true, "ru"), "a1".includes(1), "null".indexOf(null));
        \\print(JSON.stringify(["  a b  ".trim(), "\t\n x ﻿".trim(), "  x ".trimStart(), "  x ".trimEnd(), "".trim(), String.prototype.trim.call(" 5 "), String.prototype.trim.call(7)]));
        \\let rope = "  "; for (let i = 0; i < 4; i++) rope += "ab "; print(JSON.stringify(rope.trim()), rope.includes("b a"), rope.indexOf("ab", 3), rope.endsWith("ab "));
    ,
        \\350 0
        \\4 true true true 17 -1 false true 4 true
        \\TypeError
        \\TypeError
        \\TypeError
        \\2 true true 0
        \\["a b","x","x ","  x","","5","7"]
        \\"ab ab ab ab" true 5 true
        \\
    );
}

test "array entries and keys iterate without result objects" {
    try helpers.expectPrints(
        \\const arr = ["x", "y", "z"];
        \\print(JSON.stringify([...arr.entries()]), [...arr.keys()].join(), JSON.stringify(Array.from([1, , 3].entries())));
        \\const out = []; for (const [i, v] of arr.entries()) out.push(i + v); for (const k of arr.keys()) out.push(k); print(out.join());
        \\const e = arr.entries(); const first = e.next().value; first.push(9); print(JSON.stringify(first), JSON.stringify(e.next().value), Array.isArray(first));
        \\const growing = [1, 2], seen = []; for (const [i, v] of growing.entries()) { seen.push(i + ":" + v); if (i == 0) growing.push(3); } print(seen.join());
        \\const getter = [1, 2, 3]; Object.defineProperty(getter, 1, {get() { return "G"; }}); print(JSON.stringify([...getter.entries()]));
        \\print(new Map([...arr.entries()]).get(2), new Map(arr.entries()).size, Object.fromEntries(arr.entries())[1]);
    ,
        \\[[0,"x"],[1,"y"],[2,"z"]] 0,1,2 [[0,1],[1,null],[2,3]]
        \\0x,1y,2z,0,1,2
        \\[0,"x",9] [1,"y"] true
        \\0:1,1:2,2:3
        \\[[0,1],[1,"G"],[2,3]]
        \\z 3 y
        \\
    );
}

test "array callbacks keep their result and receiver semantics" {
    try helpers.expectPrints(
        \\const a = [1, 2, 3, 4, 5, 6];
        \\print(a.filter(x => x & 1).join(), a.filter(() => false).length, a.filter((x, i, arr) => { if (i == 0) arr.push(9); return true; }).join(), JSON.stringify([1, , 3].filter(() => true)));
        \\class Sub extends Array {} const f = new Sub(1, 2, 3).filter(x => x > 1); print(f instanceof Sub, f.join(), f.length);
        \\const odd = [1, 2, 3]; odd.constructor = {[Symbol.species]: function () { return {length: 0, odd: true}; }}; const kept = odd.filter(() => true); print(kept.odd, kept[0], kept[2], kept.length);
        \\print(a.map(x => x * 2).join(), a.some(x => x > 8), a.every(x => x > 0), a.find(x => x > 3), a.findIndex(x => x > 3), a.findLast(x => x < 3), a.reduce((p, c) => p + c, 0));
        \\const objects = []; for (let i = 0; i < 5000; i++) objects.push({i});
        \\const thirds = objects.filter(o => { if (o.i % 500 == 0) { const junk = []; for (let j = 0; j < 2000; j++) junk.push({j}); } return o.i % 3 == 0; }); print(thirds.length, thirds[100].i, thirds[thirds.length - 1].i);
        \\print([1, 2].map(function (x) { return x + this.k; }, {k: 5}).join(), [3, 1, 2].sort((x, y) => x - y).join());
        \\let cb = function (x) { return x > 2; }, count = 0; for (let i = 0; i < 1000; i++) { count += a.filter(cb).length; if (i == 500) cb = function (x) { return x > 4; }; } print(count);
    ,
        \\1,3,5 0 1,2,3,4,5,6 [1,3]
        \\true 2,3 2
        \\true 1 3 0
        \\2,4,6,8,10,12,18 true true 4 3 2 30
        \\1667 300 4998
        \\6,7 1,2,3
        \\4002
        \\
    );
}

test "Object.keys/values/entries list a dense Array's indices before its named data" {
    try helpers.expectPrints(
        \\var a=[1,{x:2},"c"]; a.foo=5; a.bar="z";
        \\print(JSON.stringify([Object.keys(a),Object.values(a),Object.entries(a)]));
        \\var b=[1,2]; Object.defineProperty(b,"h",{value:1,enumerable:false}); print(JSON.stringify([Object.keys(b),Object.entries(b)]));
        \\var c=[]; c[3]=1; c.x=1; print(JSON.stringify(Object.keys(c)));
        \\var d=[5,6]; d["3000000000"]=1; d.q=2; print(JSON.stringify(Object.keys(d)));
        \\var e=[1,2]; Object.defineProperty(e,"g",{get(){return 1},enumerable:true}); print(JSON.stringify(Object.entries(e)));
        \\class A extends Array{}; var f=new A(); f.push(1,2); f.k=3; print(JSON.stringify(Object.entries(f)));
    ,
        \\[["0","1","2","foo","bar"],[1,{"x":2},"c",5,"z"],[["0",1],["1",{"x":2}],["2","c"],["foo",5],["bar","z"]]]
        \\[["0","1"],[["0",1],["1",2]]]
        \\["3","x"]
        \\["0","1","3000000000","q"]
        \\[["0",1],["1",2],["g",1]]
        \\[["0",1],["1",2],["k",3]]
        \\
    );
}

test "for-in over an Array yields index strings and skips elements removed mid-walk" {
    try helpers.expectPrints(
        \\var a=[1,2,3,4,5]; var o=[]; for (var k in a){ o.push(k); if(k==="1") a.length=3; } print(o.join());
        \\var b=[1,2,3]; b.x=1; var o2=[]; for (var k in b){ o2.push(typeof k + k); delete b[2]; } print(o2.join());
        \\var c=[1,,3]; var o3=[]; for (var k in c) o3.push(k); print(o3.join());
        \\print([1000,256,255,99999,4294967294].map(n=>{var x=[]; x[n]=1; for (var k in x) return k;}).join());
    ,
        \\0,1,2
        \\string0,string1,stringx
        \\0,2
        \\1000,256,255,99999,4294967294
        \\
    );
}

test "assigning a new index key on an ordinary object honors every prototype holder" {
    try helpers.expectPrintsFresh(
        \\"use strict";
        \\var out=[];
        \\var p={}; Object.defineProperty(p,"3",{set(v){out.push("set"+v)},configurable:true}); var o=Object.create(p); o[3]=7; out.push(Object.keys(o).length);
        \\var q={}; Object.defineProperty(q,"2",{value:1,writable:false}); var o2=Object.create(q); try{o2[2]=5;out.push("noerr")}catch(e){out.push(e.name)} out.push(o2.hasOwnProperty(2));
        \\var o3=Object.create([10,20,30]); o3[1]=5; out.push(o3.hasOwnProperty(1), o3[1], Object.getPrototypeOf(o3)[1]);
        \\var o4=Object.create(new String("abc")); try{o4[1]="z";out.push("noerr")}catch(e){out.push(e.name)} out.push(o4.hasOwnProperty(1));
        \\var args=(function(){return arguments})(1,2); var o5=Object.create(args); o5[0]=9; out.push(o5.hasOwnProperty(0), args[0]);
        \\var fr=Object.freeze([1,2]); var o6=Object.create(fr); try{o6[0]=3;out.push("noerr")}catch(e){out.push(e.name)}
        \\var o7={}; o7[5]=1; o7[2]=2; o7.a=3; out.push(JSON.stringify(Object.keys(o7)));
        \\Object.prototype[11]=1; var arr=[]; arr.length=20; out.push(arr[11], [].concat(arr).length); delete Object.prototype[11];
        \\var o8={}; Object.setPrototypeOf(o8, new Proxy({}, {set(t,k,v,r){out.push("trap"+k); return true}})); o8[4]=1; out.push(o8.hasOwnProperty(4));
        \\var ne=Object.preventExtensions({}); try{ne[1]=1;out.push("noerr")}catch(e){out.push(e.name)}
        \\print(out.join());
    ,
        \\set7,0,TypeError,false,true,5,20,TypeError,false,true,1,TypeError,["2","5","a"],1,20,trap4,false,TypeError
        \\
    );
}

test "assigning an Array index past its dense elements keeps length and prototype holders" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var a=[]; a[5]=1; a[2]=2; out.push(a.length, JSON.stringify(Object.keys(a)));
        \\var h=[,,]; Array.prototype[0]=5; out.push(h[0]); Array.prototype[3]=6; out.push([0,1,2,,4][3]); delete Array.prototype[0]; delete Array.prototype[3];
        \\var p=[]; Object.defineProperty(Array.prototype,"7",{set(v){out.push("S"+v)},configurable:true}); var b=[]; b[7]=1; out.push(b.length); delete Array.prototype[7];
        \\var c=[1,2,3]; Object.defineProperty(c,"length",{writable:false}); c[10]=1; out.push(c.length, c[10]);
        \\var d=[1,2]; d[100]=3; d[1]=9; d[50]=4; out.push(d.length, d[1], d[50], JSON.stringify(Object.keys(d)));
        \\class A extends Array{}; var e=new A(); e[3]=1; out.push(e.length);
        \\var f=[]; Object.preventExtensions(f); f[2]=1; out.push(f.length, f[2]);
        \\var g=Object.create(null); var arr=[]; Object.setPrototypeOf(arr,g); arr[4]=1; out.push(arr.length);
        \\print(out.join());
    ,
        \\6,["2","5"],5,6,S1,0,3,,101,9,4,["0","1","50","100"],4,0,,5
        \\
    );
}

test "URI encode and decode round-trip long Latin-1 and mixed text with every error" {
    try helpers.expectPrints(
        \\var out=[];
        \\var s="x".repeat(9000)+"\u00e9\u00ff\u0080 /?&="+"y".repeat(9000);
        \\var e=encodeURIComponent(s); out.push(e.length, e.slice(8998,9030), decodeURIComponent(e)===s, decodeURI(encodeURI(s))===s);
        \\out.push(encodeURI("a b;/?#"), encodeURIComponent("\u65e5\ud83d\ude00"));
        \\for (const bad of ["\ud800", "a\udc00"]) { try{encodeURIComponent(bad); out.push("noerr")}catch(e){out.push(e.name)} }
        \\for (const bad of ["%", "%zz", "%C3", "%C3%28", "%E0%80%80"]) { try{decodeURIComponent(bad); out.push("noerr")}catch(e){out.push(e.name)} }
        \\out.push(decodeURI("%3B%2F%41"), decodeURIComponent("%3B%2F%41"));
        \\print(out.join("|"));
    ,
        \\18033|xx%C3%A9%C3%BF%C2%80%20%2F%3F%26|true|true|a%20b;/?#|%E6%97%A5%F0%9F%98%80|URIError|URIError|URIError|URIError|URIError|URIError|URIError|%3B%2FA|;/A
        \\
    );
}

test "Latin-1 string order and equality across the sixteen-byte boundary" {
    try helpers.expectPrints(
        \\var p="abcdefghijklmnop", out=[];
        \\for (const [x,y] of [[p+"a",p+"b"],[p,p+"a"],[p+"ÿ",p+"þ"],[p+p+"x",p+p+"x"],["x"+p,"y"+p],[p.slice(0,15)+"z",p]]) out.push((x<y)+""+(x>y)+(x===y));
        \\print(out.join());
    ,
        \\truefalsefalse,truefalsefalse,falsetruefalse,falsefalsetrue,truefalsefalse,falsetruefalse
        \\
    );
}

test "Array search for a string needle matches ropes, other widths and holes" {
    try helpers.expectPrints(
        \\var r="ab"+"cd".repeat(3); var flat="abcdcdcd"; var a=[1,"x",r,"abcdcdce",flat,NaN,"é","ā"];
        \\print(a.indexOf("abcdcdcd"), a.includes("abcdcdcd"), a.lastIndexOf("abcdcdcd"), a.indexOf("x"), a.indexOf("y"), a.includes(NaN), a.indexOf("é"), a.indexOf("ā"), a.lastIndexOf("x"), [,"a"].includes(undefined), ["a",,"a"].indexOf("a",1));
        \\var w=["āb","ab"]; print(w.indexOf("ab"), w.indexOf("āb"), w.includes("ab"));
    ,
        \\2 true 4 1 -1 true 6 7 1 true 2
        \\1 0 true
        \\
    );
}

test "Set methods use a native has directly and still call a replaced or set-like one" {
    try helpers.expectPrints(
        \\var out=[]; var a=new Set([1,2,3,4]), b=new Set([3,4,5]);
        \\out.push([...a.union(b)], [...a.intersection(b)], [...a.difference(b)], [...a.symmetricDifference(b)], a.isSubsetOf(b), a.isSupersetOf(new Set([1,2])), a.isDisjointFrom(new Set([9])));
        \\var calls=0; var like={size:2, has(k){calls++; return k===1||k===9}, keys(){ return [1,9][Symbol.iterator](); }};
        \\out.push([...a.intersection(like)], [...a.union(like)], [...a.difference(like)], calls);
        \\var m=new Map([[1,'x'],[3,'y']]); out.push([...a.intersection(m)], a.isSupersetOf(m));
        \\var c=new Set([1,2]); c.has=function(){ calls+=100; return true }; out.push([...new Set([1,7]).intersection(c)], calls);
        \\var big=new Set(); for(let i=0;i<3;i++) big.add(i); var sub=class extends Set{}; var s2=new sub([2,5]); out.push([...big.intersection(s2)], [...s2.union(big)].length, s2.union(big) instanceof sub);
        \\print(JSON.stringify(out));
    ,
        \\[[1,2,3,4,5],[3,4],[1,2],[1,2,5],false,true,true,[1],[1,2,3,4,9],[2,3,4],0,[1,3],true,[1,7],200,[2],4,false]
        \\
    );
}

test "matchAll for-of steps the native iterator and still honors patched next and exec" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\for (const m of "a1b22c".matchAll(/\d+/g)) out.push(m[0]+"@"+m.index);
        \\for (const m of "abc".matchAll(/(?:)/g)) out.push("e"+m.index);
        \\for (const m of "\u{1F600}x".matchAll(/(?:)/gu)) out.push("u"+m.index);
        \\try { "a".matchAll(/a/); } catch(e) { out.push(e.name); }
        \\var re=/o/g; var calls=0; re.exec=function(s){ calls++; return calls<3 ? {0:"o", index:calls, length:1} : null; };
        \\for (const m of "foo".matchAll(re)) out.push("x"+m.index); out.push(calls);
        \\var it="aXbX".matchAll(/X/g); out.push(JSON.stringify(it.next()), JSON.stringify([...it].map(m=>m.index)), JSON.stringify(it.next()));
        \\var proto=Object.getPrototypeOf("".matchAll(/a/g)); var orig=proto.next; proto.next=function(){ out.push("patched"); return orig.call(this); };
        \\for (const m of "aa".matchAll(/a/g)) out.push(m.index); proto.next=orig;
        \\var gi="x1y2".matchAll(/(\d)/g); for (const [all,d] of gi) out.push(d);
        \\print(out.join("|"));
    ,
        \\1@1|22@3|e0|e1|e2|e3|u0|u2|u3|TypeError|x1|x2|0|{"value":["X"],"done":false}|[3]|{"done":true}|patched|0|patched|1|patched|1|2
        \\
    );
}

test "Array.from over an array-like re-checks the chain for indices and appends densely" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\out.push(JSON.stringify(Array.from({length:3})), JSON.stringify(Array.from({length:3},(v,i)=>i*2)), JSON.stringify(Array.from({length:2,0:"a"})));
        \\var src={length:4}; out.push(JSON.stringify(Array.from(src,(v,i)=>{ if(i==1) src[2]="late"; return v; })));
        \\var p={length:3}; var o=Object.create(p); out.push(JSON.stringify(Array.from({length:3,__proto__:{1:"proto"}})));
        \\Object.prototype[0]="op"; out.push(JSON.stringify(Array.from({length:2}))); delete Object.prototype[0];
        \\class C{ constructor(n){ this.n=n; } } var r=Array.from.call(C,{length:2},(v,i)=>i); out.push(r instanceof C, r[1], r.length, r.n);
        \\class S extends Array{} var s=S.from({length:3},(_,i)=>i); out.push(s instanceof S, s.length, s[2]);
        \\var g={length:2}; Object.defineProperty(g,1,{get(){return "g"}}); out.push(JSON.stringify(Array.from(g)));
        \\out.push(Array.from({length:3},function(){return this.k},{k:9}).join());
        \\print(out.join("|"));
    ,
        \\[null,null,null]|[0,2,4]|["a",null]|[null,null,"late",null]|[null,"proto",null]|["op",null]|true|1|2|2|true|3|2|[null,"g"]|9,9,9
        \\
    );
}

test "Latin-1 case mapping keeps the multi-character and out-of-range upper cases" {
    try helpers.expectPrints(
        \\var all=""; for(let i=0xb0;i<256;i++) all+=String.fromCharCode(i);
        \\print(all.toLowerCase()===all.split("").map(c=>c.toLowerCase()).join(""), "ßtraße".toUpperCase(), "ÿµ".toUpperCase().length, "ÀÉ x".toLowerCase(), "àé日".toUpperCase(), "ΣΑΣ".toLowerCase());
    ,
        \\true SSTRASSE 2 àé x ÀÉ日 σας
        \\
    );
}

test "a capability for the intrinsic Promise skips the executor while subclasses still construct" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\class MyP extends Promise { constructor(ex){ out.push("ctor"); super(ex); } }
        \\var p=MyP.resolve(1).then(v=>v+1); out.push(p instanceof MyP);
        \\var q=Promise.withResolvers(); out.push(typeof q.resolve, q.promise instanceof Promise);
        \\var savedThen=Promise.prototype.then; var thenCalls=0; Promise.prototype.then=function(a,b){ thenCalls++; return savedThen.call(this,a,b); };
        \\(async()=>{ for await (const v of [1,2]) out.push("v"+v); Promise.prototype.then=savedThen; out.push("then"+(thenCalls>0)); print(out.join()); })();
    ,
        \\ctor,ctor,true,function,true,v1,v2,thenfalse
        \\
    );
}

test "Proxy set and has results are checked against a plain target's shape" {
    try helpers.expectPrints(
        \\var out=[];
        \\var t={}; Object.defineProperty(t,"ro",{value:1,writable:false,configurable:false}); Object.defineProperty(t,"acc",{get(){return 1},configurable:false});
        \\var p=new Proxy(t,{set(){return true}, has(){return false}});
        \\try{ p.ro=1; out.push("same-ok") }catch(e){ out.push(e.name) }
        \\try{ p.ro=2; out.push("diff-ok") }catch(e){ out.push(e.name) }
        \\try{ p.acc=2; out.push("acc-ok") }catch(e){ out.push(e.name) }
        \\try{ p.fresh=2; out.push("fresh-ok") }catch(e){ out.push(e.name) }
        \\try{ out.push("ro" in p) }catch(e){ out.push(e.name) }
        \\try{ out.push("zz" in p) }catch(e){ out.push(e.name) }
        \\var t2={a:1}; Object.preventExtensions(t2); var p2=new Proxy(t2,{has(){return false}});
        \\try{ out.push("a" in p2) }catch(e){ out.push(e.name) }
        \\var arr=[1,2]; var pa=new Proxy(arr,{set(){return true}}); pa[0]=5; pa.length=9; out.push(arr.join());
        \\print(out.join());
    ,
        \\same-ok,TypeError,TypeError,fresh-ok,TypeError,false,TypeError,1,2
        \\
    );
}

test "an index assignment on an ordinary object keeps own read-only, accessor and frozen rules" {
    try helpers.expectPrints(
        \\var out=[];
        \\var o={}; o[1]=1; o[1]=o[1]+1; out.push(o[1]);
        \\var r={}; Object.defineProperty(r,2,{value:5,writable:false,configurable:true}); r[2]=9; out.push(r[2]);
        \\var a={}; var got; Object.defineProperty(a,3,{set(v){got=v},configurable:true}); a[3]=7; out.push(got, Object.keys(a).length);
        \\var f=Object.freeze({}); f[4]=1; out.push(4 in f);
        \\var p=Object.create(Object.create(null)); p[5]=6; out.push(p.hasOwnProperty === undefined, Object.getOwnPropertyNames(p).join());
        \\var q=Object.create([10,20]); q[0]=1; out.push(q[0], Object.getPrototypeOf(q)[0]);
        \\print(out.join());
    ,
        \\2,5,7,0,false,true,5,1,10
        \\
    );
}

test "a sparse Array index assignment keeps length, read-only elements and prototype setters" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var a=[]; a[10]=1; a[3]=2; a[10]=5; out.push(a.length, a[3], a[10]);
        \\var r=[]; r[5]=1; Object.defineProperty(r,5,{writable:false}); r[5]=9; out.push(r[5]);
        \\var l=[]; l[2]=1; Object.defineProperty(l,"length",{writable:false}); l[7]=1; out.push(l.length, 7 in l);
        \\Object.defineProperty(Array.prototype,9,{set(v){out.push("S"+v)},configurable:true}); var s=[]; s[20]=1; s[9]=4; out.push(s.length); delete Array.prototype[9];
        \\class A extends Array{}; var c=new A(); c[4]=1; out.push(c.length);
        \\print(out.join());
    ,
        \\11,2,5,1,3,false,S4,21,5
        \\
    );
}

test "a computed string-key assignment creates through the single walk and keeps exotic receivers" {
    try helpers.expectPrints(
        \\var out=[]; var k=["a","b","c","d","e","length","1.5","-0","foo"];
        \\var p={}; Object.defineProperty(p,"a",{set(v){out.push("S"+v)},configurable:true}); Object.defineProperty(p,"b",{value:1,writable:false});
        \\var o=Object.create(p); o[k[0]]=1; o[k[1]]=2; o[k[2]]=3; out.push(Object.keys(o).join(), o.b);
        \\var px=Object.create(new Proxy({}, {set(t,kk,v){out.push("P"+kk); return true}})); px[k[3]]=4; out.push(px.hasOwnProperty("d"));
        \\var ta=new Float64Array(2); ta[k[6]]=7; ta[k[7]]=8; out.push(ta.hasOwnProperty("1.5"), ta["-0"], Object.keys(ta).join());
        \\var arr=[1,2,3]; arr[k[5]]=1; out.push(arr.length); arr[k[8]]=9; out.push(arr.foo);
        \\var fz=Object.freeze({}); fz[k[4]]=1; out.push("e" in fz);
        \\var s=new String("ab"); s[k[5]]=9; out.push(s.length);
        \\(function(){ "use strict"; try{ var q=Object.preventExtensions({}); q[k[4]]=1; out.push("noerr") }catch(e){ out.push(e.name) } })();
        \\function f(){ arguments[k[8]]=1; return arguments.foo } out.push(f(1));
        \\print(out.join());
    ,
        \\S1,c,1,Pd,false,false,,0,1,1,9,false,2,TypeError,1
        \\
    );
}

test "an int-key read walks a plain chain to undefined and defers to getters, wrappers and proxies" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var o={}; o[3]=1; out.push(o[3], o[4], o[-1]);
        \\var p=Object.create({5:"p"}); out.push(p[5], p[6]);
        \\var g={}; Object.defineProperty(g,7,{get(){return "g"}}); out.push(g[7]);
        \\var a=[1,2]; out.push(a[5], a[-1]); a["-1"]="neg"; out.push(a[-1]);
        \\var s=Object.create(new String("xyz")); out.push(s[1]);
        \\Object.prototype[8]="op"; out.push(({})[8], [][8]); delete Object.prototype[8];
        \\var pr=Object.create(new Proxy({}, {get(t,k){return "px"+k}})); out.push(pr[9]);
        \\var arrP=Object.create([7,8]); out.push(arrP[1]);
        \\print(out.join());
    ,
        \\1,,,p,,g,,,neg,y,op,op,px9,8
        \\
    );
}

test "an int key in a plain chain answers from elements and shapes and defers to wrappers and proxies" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var o={1:1}; out.push(1 in o, 2 in o, -1 in o);
        \\var g={}; Object.defineProperty(g,3,{get(){return 1}}); out.push(3 in g);
        \\var p=Object.create([5,6]); out.push(1 in p, 2 in p);
        \\var s=Object.create(new String("ab")); out.push(1 in s, 2 in s);
        \\var a=[1,,3]; out.push(1 in a, 2 in a, 5 in a); a["-2"]=1; out.push(-2 in a);
        \\Object.prototype[7]=1; out.push(7 in {}, 7 in []); delete Object.prototype[7];
        \\var px=Object.create(new Proxy({}, {has(t,k){return k==="9"}})); out.push(9 in px, 8 in px);
        \\try { 1 in 5 } catch(e) { out.push(e.name) }
        \\print(out.join());
    ,
        \\true,false,false,true,true,false,true,false,false,true,false,true,true,true,true,false,TypeError
        \\
    );
}

test "a JSON reviver's context.source is the raw source span of each surviving primitive" {
    try helpers.expectPrints(
        \\var out=[];
        \\JSON.parse('{"a":1.50,"b":"\\u00e9x","c":[true,null,1e3],"d":{"e":"\u4e2d"}}', function(k,v,ctx){ out.push(k+":"+(ctx&&ctx.source)); return v; });
        \\JSON.parse('[1,2]', function(k,v,ctx){ if(k==="0") this[1]=5; out.push(k+"="+(ctx.source)); return v; });
        \\print(out.join("|"));
    ,
        \\a:1.50|b:"\u00e9x"|0:true|1:null|2:1e3|c:undefined|e:"中"|d:undefined|:undefined|0=1|1=undefined|=undefined
        \\
    );
}

test "iterating a numeric TypedArray steps natively and keeps resize, out-of-bounds and BigInt semantics" {
    try helpers.expectPrints(
        \\var out=[];
        \\var f=new Float64Array([1.5,-0,NaN,2]); for(const v of f) out.push(Object.is(v,-0)?"-0":String(v));
        \\out.push([...new Uint8Array([1,2,3])].join(), [...new Int16Array([5,6]).keys()].join(), [...new Uint8Array([7,8]).entries()].join("|"));
        \\var big=new BigInt64Array([1n,2n]); for(const v of big) out.push(typeof v);
        \\var rab=new ArrayBuffer(8,{maxByteLength:16}); var u=new Uint8Array(rab); var n=0; for(const v of u){ n++; if(n==2) rab.resize(16); } out.push(n);
        \\var rab2=new ArrayBuffer(8,{maxByteLength:16}); var u2=new Uint8Array(rab2,4,4); try{ for(const v of u2){ rab2.resize(2); } out.push("noerr") }catch(e){ out.push(e.name) }
        \\var e=new Uint8Array(0); for(const v of e) out.push("x"); out.push("empty");
        \\var [a,b]=new Float32Array([0.5,1.5]); out.push(a+b);
        \\print(out.join(","));
    ,
        \\1.5,-0,NaN,2,1,2,3,0,1,0,7|1,8,bigint,bigint,16,TypeError,empty,2
        \\
    );
}

test "TypedArray set from an Array reads dense Numbers directly and re-reads after a conversion" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var u=new Uint8Array(6); u.set([1,2.7,-1,300],1); out.push(u.join());
        \\var f=new Float32Array(4); var arr=[1,{valueOf(){ arr[2]=99; return 5}},3,4]; f.set(arr); out.push(f.join());
        \\var h=new Int16Array(3); h.set([1,,3]); out.push(h.join());
        \\Array.prototype[1]=7; var h2=new Int16Array(3); h2.set([1,,3]); out.push(h2.join()); delete Array.prototype[1];
        \\var b=new BigInt64Array(2); try{ b.set([1,2]); out.push("noerr") }catch(e){ out.push(e.name) }
        \\try{ new Uint8Array(2).set([1,2,3]) }catch(e){ out.push(e.name) }
        \\var c=new Uint8ClampedArray(3); c.set([300,-5,1.5]); out.push(c.join());
        \\print(out.join("|"));
    ,
        \\0,1,2,255,44,0|1,5,99,4|1,0,3|1,7,3|TypeError|RangeError|255,0,2
        \\
    );
}

test "iterating an arguments object steps natively and keeps length, mapping and hole semantics" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\function s(){ "use strict"; return [...arguments].join(); } out.push(s(1,2,3));
        \\function m(a,b){ a=9; var r=[]; for(const v of arguments) r.push(v); return r.join(); } out.push(m(1,2,3));
        \\function lenset(){ arguments.length=2; return [...arguments].join(); } out.push(lenset(1,2,3));
        \\function lenbig(){ arguments.length=5; return [...arguments].map(String).join(); } out.push(lenbig(1,2));
        \\function del(){ delete arguments[1]; return [...arguments].map(String).join(); } out.push(del(1,2,3));
        \\function acc(){ Object.defineProperty(arguments,"length",{get(){return 1}}); return [...arguments].join(); } out.push(acc(7,8));
        \\function keys(){ return [...Array.prototype.keys.call(arguments)].join(); } out.push(keys(5,6));
        \\function ent(){ return [...Array.prototype.entries.call(arguments)].join("|"); } out.push(ent(5,6));
        \\function mut(){ var r=[]; for(const v of arguments){ r.push(v); if(r.length==1) arguments[2]=99; } return r.join(); } out.push(mut(1,2,3));
        \\Object.prototype[1]="proto"; function hole(){ delete arguments[1]; return [...arguments].join(); } out.push(hole(1,2,3)); delete Object.prototype[1];
        \\print(out.join(" / "));
    ,
        \\1,2,3 / 9,2,3 / 1,2 / 1,2,undefined,undefined,undefined / 1,undefined,3 / 7 / 0,1 / 0,5|1,6 / 1,2,99 / 1,proto,3
        \\
    );
}

test "Map and Set constructors fill from native iterators directly and keep subclass adders and closing" {
    try helpers.expectPrints(
        \\var out=[];
        \\function* g(){ yield 1; yield 2; yield 1; }
        \\out.push(new Set(g()).size, [...new Set(new Map([[1,2],[3,4]]).keys())].join(), new Set("abca").size, new Set(new Int8Array([1,1,2])).size);
        \\out.push(JSON.stringify([...new Map(new Map([[1,"a"],[2,"b"]]).entries())]), JSON.stringify([...new Map(new Set([[5,6]]))]));
        \\try { new Map(new Set([1])) } catch(e) { out.push(e.name) }
        \\class S extends Set { add(v){ out.push("add"+v); return super.add(v); } } new S(new Set([7,8]));
        \\var closed=0; var it={ [Symbol.iterator](){ return { next(){ return {value:1,done:false} }, return(){ closed++; return {} } } } };
        \\try { new Map(it) } catch(e) { out.push(e.name, closed) }
        \\print(out.join("|"));
    ,
        \\2|1,3|3|2|[[1,"a"],[2,"b"]]|[[5,6]]|TypeError|add7|add8|TypeError|1
        \\
    );
}

test "short flat string concatenation agrees with the general path at every threshold" {
    try helpers.expectPrints(
        \\var out=[];
        \\for (const [la,lb] of [[1,1],[511,1],[512,1],[1,512],[1,513],[600,600]]) {
        \\  var a="a".repeat(la), b="b".repeat(lb); var s=a+b;
        \\  out.push(s.length===la+lb && s[0]==="a" && s[s.length-1]==="b" && s.indexOf("b")===la);
        \\}
        \\var w="日"+"x", p="%"+"2F", q="%2"+"F"; out.push(w.length, w.charCodeAt(0), p, q, p===q, ("ab"+"cd")===("a"+"bcd"));
        \\print(out.join());
    ,
        \\true,true,true,true,true,true,2,26085,%2F,%2F,true,true
        \\
    );
}

test "Error.prototype.toString joins name and message as strings" {
    try helpers.expectPrints(
        \\var out=[];
        \\out.push(String(new RangeError("bad")), String(new Error()), String(new TypeError("")), Error.prototype.toString.call({name:"N"}), Error.prototype.toString.call({message:"m"}), Error.prototype.toString.call({name:"",message:"only"}), Error.prototype.toString.call({name:"日本",message:"é"}), Error.prototype.toString.call({name:{toString(){return "X"}},message:5}));
        \\try { Error.prototype.toString.call(1) } catch(e) { out.push(e.name) }
        \\print(out.join("|"));
    ,
        \\RangeError: bad|Error|TypeError|N|Error: m|only|日本: é|X: 5|TypeError
        \\
    );
}

test "Error instances read accessors, own methods and @@toPrimitive through the ordinary lookup" {
    try helpers.expectPrintsFresh(
        \\var out=[], n=0;
        \\var a=new Error("m"); Object.defineProperty(a,"name",{get(){ n++; return "G"; }});
        \\var b=new TypeError("t"); b.toString=function(){ return "own"; };
        \\var c=new RangeError("r"); c[Symbol.toPrimitive]=function(h){ return "prim:"+h; };
        \\var d=new Error("x"); Object.defineProperty(d,"message",{get(){ return "late"; }});
        \\class E extends Error { get name(){ return "E!"; } }
        \\out.push(String(a), n, String(b), `${c}`, c+"", String(d), String(new E("e")), new Error("q").message);
        \\print(out.join("|"));
    ,
        \\G: m|1|own|prim:string|prim:default|Error: late|E!: e|q
        \\
    );
}

test "OrdinaryToPrimitive shortcuts keep wrapper, Date and user method semantics" {
    try helpers.expectPrintsFresh(
        \\var out=[], log=[];
        \\var d=new Date(1000), e=new Date(3000), n=new Number(5), b=new Boolean(true);
        \\out.push(e-d, typeof (d+1), n*2, n+"", b+1, `${b}`);
        \\var g={[Symbol.toPrimitive]:Date.prototype[Symbol.toPrimitive], valueOf(){return 5}, toString(){return "s"}};
        \\out.push(g+1, g*1, `${g}`);
        \\var a={valueOf(){log.push("v");return {}}, toString(){log.push("s");return "S"}}; out.push(a+1, a*1, log.join(""));
        \\var o={toString(){return "T"}}; Object.prototype.valueOf=function(){return 99}; out.push(o+1);
        \\delete Object.prototype.valueOf; out.push(o+1);
        \\Number.prototype.valueOf=function(){return 11}; Date.prototype.valueOf=function(){return 7}; Boolean.prototype.valueOf=function(){return 4};
        \\out.push(n*2, e-d, b+1);
        \\try { ({valueOf(){return {}}, toString(){return {}}})+1 } catch(x) { out.push(x.name) }
        \\print(out.join("|"));
    ,
        \\2000|string|10|5|2|true|s1|5|s|S1|NaN|vsvs|100|T1|22|0|5|TypeError
        \\
    );
}

test "String.prototype.concat drops empty parts and keeps conversion order" {
    try helpers.expectPrints(
        \\var log=[], o={toString(){log.push("o");return ""}}, p={toString(){log.push("p");return "P"}};
        \\var out=[`${{}}`, "".concat("x"), "a".concat(""), "".concat(o, p, ""), "".concat(), "".concat("", "").length, `${"y"}`, "".concat(1, ""), log.join("")];
        \\print(out.join("|"));
    ,
        \\[object Object]|x|a|P||0|y|1|op
        \\
    );
}

test "GetIterator takes an iterator's intrinsic @@iterator as itself and honors overrides" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var m=new Map([[1,2],[3,4]]), s=new Set([5,6]);
        \\out.push([...m.values()].join(), Array.from(s.values()).join(), [...m.entries()].length);
        \\var it=s.values(); it.next(); out.push([...it].join());
        \\function* g(){ yield 1; yield 2 } out.push([...g()].join(), Array.from(g()).join());
        \\var calls=0; var IP=Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]()));
        \\var orig=IP[Symbol.iterator];
        \\IP[Symbol.iterator]=function(){ calls++; return orig.call(this) };
        \\out.push([...m.keys()].join(), new Set(s.values()).size, calls);
        \\IP[Symbol.iterator]=orig;
        \\Promise.all(new Set([Promise.resolve(7)]).values()).then(v=>{ out.push(v.join()); print(out.join("|")) });
    ,
        \\2,4|5,6|2|6|1,2|1,2|1,3|2|2|7
        \\
    );
}

test "iterator method and next lookups keep getters, own overrides and proxies" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\function* g(){ yield 1; yield 2 }
        \\var it=g(); it.next=function(){ return {done:true} }; out.push([...it].length);
        \\var GP=Object.getPrototypeOf(g.prototype); var on=GP.next;
        \\Object.defineProperty(GP,'next',{get(){ out.push("get"); return on }, configurable:true});
        \\out.push([...g()].join()); Object.defineProperty(GP,'next',{value:on,writable:true,configurable:true});
        \\var m=new Map([[1,1]]).keys(); m[Symbol.iterator]=function(){ return [9][Symbol.iterator]() }; out.push([...m].join());
        \\var a=[1,2]; Object.defineProperty(a, Symbol.iterator, {get(){ out.push("ai"); return Array.prototype.values }}); out.push([...a].join());
        \\var p=new Proxy([3,4],{}); out.push([...p].join());
        \\print(out.join("|"));
    ,
        \\0|get|1,2|9|ai|1,2|3,4
        \\
    );
}

test "Object.fromEntries reads a dense entry array in place and keeps observable paths" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\out.push(JSON.stringify(Object.fromEntries([["a",1],["b",2],[3,"x"],["a",9],[Symbol.iterator,0]].slice(0,4))));
        \\var s=Symbol("s"); var o=Object.fromEntries([[s,1],[true,2],[null,3],[undefined,4],[1.5,5]]); out.push(o[s], o.true, o.null, o.undefined, o["1.5"]);
        \\var k={toString(){out.push("ts"); return "K"}}; out.push(Object.fromEntries([["a",1],[k,2]]).K);
        \\var log=[]; var orig=Array.prototype[Symbol.iterator];
        \\Object.defineProperty(Array.prototype, Symbol.iterator, {get(){ log.push("g"); return orig }, configurable:true});
        \\out.push(Object.keys(Object.fromEntries([["q",1]])).join(), log.join(""));
        \\Object.defineProperty(Array.prototype, Symbol.iterator, {value:orig, writable:true, configurable:true});
        \\try { Object.fromEntries([1]) } catch(e){ out.push(e.name) }
        \\try { Object.fromEntries(5) } catch(e){ out.push(e.name) }
        \\var holey=[["a",1],,["b",2]]; try { Object.fromEntries(holey) } catch(e){ out.push(e.name) }
        \\out.push(JSON.stringify(Object.fromEntries(new Map([["m",1]]))));
        \\var withGetter=[["a",1]]; Object.defineProperty(withGetter[0], 1, {get(){ out.push("gv"); return 7 }}); out.push(Object.fromEntries(withGetter).a);
        \\out.push(JSON.stringify(Object.fromEntries([])), Object.getPrototypeOf(Object.fromEntries([]))===Object.prototype);
        \\print(out.join("|"));
    ,
        \\{"3":"x","a":9,"b":2}|1|2|3|4|5|ts|2|q|g|TypeError|TypeError|TypeError|{"m":1}|gv|7|{}|true
        \\
    );
}

test "iterator helpers step natively through chains and keep protocol order" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var a=[1,2,3,4,5,6,7,8];
        \\out.push(a.values().map(x=>x*2).filter(x=>x>4).toArray().join());
        \\out.push(a.values().take(3).drop(1).toArray().join(), [...a.values().flatMap(x=>[x,-x]).take(4)].join());
        \\out.push(Iterator.concat([1,2],[3]).map(x=>x+1).toArray().join());
        \\var log=[]; var it={ i:0, next(){ log.push("n"); return this.i<3?{value:this.i++,done:false}:{value:9,done:true} }, return(){ log.push("r"); return {} }, __proto__: Iterator.prototype };
        \\out.push(it.map(x=>x*10).toArray().join(), log.join(""));
        \\var it2={ i:0, next(){ return {value:this.i++,done:false} }, return(){ out.push("closed"); return {} }, __proto__: Iterator.prototype };
        \\out.push(it2.map(x=>x).take(2).toArray().join());
        \\function* g(){ yield 1; yield 2; yield 3 }
        \\out.push(g().map(x=>x*3).toArray().join());
        \\var h=a.values().map(x=>{ if(x===3) throw new RangeError("t"); return x });
        \\try { h.toArray() } catch(e){ out.push(e.name, JSON.stringify(h.next())) }
        \\var m=a.values().map(x=>x); m.next(); out.push(JSON.stringify(m.next()), [...m].length);
        \\var getterNext={ get next(){ out.push("gn"); return ()=>({done:true}) }, __proto__: Iterator.prototype };
        \\out.push(getterNext.filter(x=>x).toArray().length);
        \\var r=a.values().filter(x=>x&1); var rr=r.next(); out.push(rr.value, rr.done, Object.keys(rr).join());
        \\out.push(Iterator.zip([[1,2],[3,4]]).map(p=>p.join("")).toArray().join());
        \\for (const v of a.values().map(x=>x+100).take(2)) out.push(v);
        \\out.push(Array.from(a.values().filter(x=>x>6)).join(), new Set(a.values().map(x=>x%3)).size);
        \\print(out.join("|"));
    ,
        \\6,8,10,12,14,16|2,3|1,-1,2,-2|2,3,4|0,10,20|nnnn|closed|0,1|3,6,9|RangeError|{"done":true}|{"value":2,"done":false}|6|gn|0|1|false|value,done|13,24|101|102|7,8|3
        \\
    );
}

test "typed array and collection iteration starts keep validation and overrides" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var ta=new Float64Array([1,2,3]); const [a,b]=ta; out.push(a+b);
        \\for (const v of new Int8Array([4,5])) out.push(v);
        \\out.push([...new Uint8Array([7,8])].join(), Array.from(new Int16Array([9])).join());
        \\var ab=new ArrayBuffer(8, {maxByteLength:16}); var r=new Uint8Array(ab, 4, 4); ab.resize(2);
        \\try { for (const v of r) out.push(v) } catch(e){ out.push(e.name) }
        \\var d=new Uint8Array(new ArrayBuffer(4)); d.buffer.transfer(); try { const [x]=d } catch(e){ out.push(e.name) }
        \\var t2=new Uint8Array([1,2]); t2[Symbol.iterator]=function*(){ yield 42 }; out.push([...t2].join());
        \\var ov=Object.getPrototypeOf(Uint8Array.prototype); var orig=ov[Symbol.iterator];
        \\ov[Symbol.iterator]=function(){ out.push("ov"); return orig.call(this) }; out.push([...new Uint8Array([3])].join());
        \\ov[Symbol.iterator]=orig;
        \\var sym=Symbol("s"); var t3=new Uint8Array(2); t3[sym]=5; out.push(t3[sym]);
        \\function* g(t){ yield* t } out.push([...g(new Uint16Array([6,7]))].join());
        \\print(out.join("|"));
    ,
        \\3|4|5|7,8|9|TypeError|TypeError|42|ov|3|5|6,7
        \\
    );
}

test "matchAll reads intrinsic flags directly and keeps observable getters and species" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\out.push([..."a1b22".matchAll(/\d+/g)].map(m=>m[0]+"@"+m.index).join());
        \\try { "x".matchAll(/x/) } catch(e){ out.push(e.name) }
        \\var r=/a/g; Object.defineProperty(r,"flags",{value:"g"}); out.push([..."aa".matchAll(r)].length);
        \\var r2=/b/gy; r2.lastIndex=1; out.push([..."bbb".matchAll(r2)].map(m=>m.index).join(), r2.lastIndex);
        \\class R extends RegExp { static get [Symbol.species](){ out.push("sp"); return RegExp } }
        \\out.push([..."cc".matchAll(new R("c","g"))].length);
        \\var log=[]; var r3=/d/g; Object.defineProperty(r3,"global",{get(){ log.push("g"); return true }});
        \\out.push([..."dd".matchAll(r3)].length, log.join(""));
        \\var it="e1".matchAll(/\d/g); out.push(JSON.stringify(it.next().value), it.next().done);
        \\out.push([..."ab".matchAll("")].length, [..."😀".matchAll(/(?:)/gu)].length);
        \\print(out.join("|"));
    ,
        \\1@1,22@3|TypeError|2|1,2|1|sp|2|2|gg|["1"]|true|3|2
        \\
    );
}

test "Array.prototype.values iterators start directly over any object source" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\function f(){ return [...arguments].join() } out.push(f(1,2,3));
        \\function g(a){ "use strict"; return Array.from(arguments).length } out.push(g(1,2));
        \\var al={length:2,0:"a",1:"b",[Symbol.iterator]:Array.prototype.values}; out.push([...al].join());
        \\for (const v of al) out.push(v);
        \\var orig=Array.prototype.values; Array.prototype.values=function(){ return [9][Symbol.iterator]() };
        \\out.push(f(4,5)); Array.prototype.values=orig;
        \\var p=new Proxy([7,8],{get(t,k){ if(k==="length") out.push("len"); return Reflect.get(t,k) }}); out.push([...p].join());
        \\function h(){ arguments[Symbol.iterator]=function*(){ yield "own" }; return [...arguments].join() } out.push(h(1));
        \\var it=Array.prototype.values.call(al); out.push(Object.prototype.toString.call(it), it.next().value);
        \\print(out.join("|"));
    ,
        \\1,2,3|2|a,b|a|b|4,5|len|len|len|7,8|own|[object Array Iterator]|a
        \\
    );
}

test "for-in over prototype chains keeps shadowing by visited keys" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\function P(){ this.a=1; this.b=2 } P.prototype.b=3; P.prototype.c=4; Object.defineProperty(P.prototype,"d",{value:5,enumerable:false});
        \\var o=new P(); Object.defineProperty(o,"c",{value:6,enumerable:false});
        \\for (const k in o) out.push(k);
        \\var q=Object.create({x:1,y:2}); q.y=3; for (const k in q) out.push(k);
        \\var arr=[1,2]; Array.prototype.extra=1; for (const k in arr) out.push(k); delete Array.prototype.extra;
        \\var r=Object.create({z:1}); for (const k in r) { out.push(k); delete Object.getPrototypeOf(r).z }
        \\print(out.join(","));
    ,
        \\a,b,y,x,0,1,extra,z
        \\
    );
}

test "spread drains pristine Map and Set iterators and keeps patched next" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var s=new Set([1,2,3]); out.push([...s].join(), [...s.values()].join(), [0,...s.keys(),9].join());
        \\var m=new Map([["a",1],["b",2]]); out.push([...m.keys()].join(), [...m.values()].join(), JSON.stringify([...m]), JSON.stringify([...m.entries()]));
        \\var it=s.values(); it.next(); out.push([...it].join(), JSON.stringify(it.next()));
        \\var s2=new Set([1,2,3]); s2.delete(2); s2.add(4); out.push([...s2].join());
        \\var e=new Set(); out.push([...e].length);
        \\function f(...a){ return a.join() } out.push(f(...s));
        \\var s3=new Set([5]); var it3=s3.values(); var orig=Object.getPrototypeOf(it3).next; Object.getPrototypeOf(it3).next=function(){ out.push("n"); return orig.call(this) };
        \\out.push([...s3].join()); Object.getPrototypeOf(it3).next=orig;
        \\var big=new Set(); for (let i=0;i<1000;i++) big.add(i); out.push([...big].length, [...big][999]);
        \\print(out.join("|"));
    ,
        \\1,2,3|1,2,3|0,1,2,3,9|a,b|1,2|[["a",1],["b",2]]|[["a",1],["b",2]]|2,3|{"done":true}|1,3,4|0|1,2,3|n|n|5|1000|999
        \\
    );
}

test "Array.from drains pristine collection iterators and keeps constructor semantics" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var m=new Map([["a",1],["b",2]]), s=new Set([3,4]);
        \\out.push(Array.from(m.keys()).join(), Array.from(m.values()).join(), JSON.stringify(Array.from(m)), Array.from(s).join(), Array.from(s, x=>x*2).join());
        \\class A extends Array {} var r=A.from(s); out.push(r instanceof A, r.length, r.join());
        \\function C(){ this.k=1 } var c=Array.from.call(C, s); out.push(c.k, c.length, c[0]);
        \\var it=s.values(); it.next(); out.push(Array.from(it).join());
        \\try { Array.from.call(function(){ return Object.defineProperty([], "length", {writable:false}) }, new Set([1])) } catch(e){ out.push(e.name) }
        \\print(out.join("|"));
    ,
        \\a,b|1,2|[["a",1],["b",2]]|3,4|6,8|true|2|3,4|1|2|3|4|TypeError
        \\
    );
}

test "put_field calls class static setters directly and keeps redefinition and legacy keys" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\class A{ static set v(x){ out.push("A"+x) } static get v(){ return 0 } }
        \\class B extends A{}
        \\for (let i=0;i<3;i++){ A.v=i; B.v=i }
        \\function F(){} Object.defineProperty(F,"w",{set(x){ out.push("F"+x) }, configurable:true}); for (let i=0;i<2;i++) F.w=i;
        \\Object.defineProperty(F,"w",{value:7,writable:true}); F.w=8; out.push(F.w);
        \\class C{ static set s(x){ this.got=x } } for (let i=0;i<2;i++) C.s=i; out.push(C.got, Object.hasOwn(C,"got"));
        \\class D extends C{} D.s=5; out.push(D.got, C.got);
        \\Object.defineProperty(A,"v",{set(x){ out.push("A2"+x) }}); A.v=9; B.v=10;
        \\function g(){} try { g.caller=1; out.push("ok") } catch(e){ out.push(e.name) }
        \\class E{ static get r(){ return 1 } } try { (function(){ "use strict"; E.r=2 })() } catch(e){ out.push(e.name) }
        \\print(out.join(","));
    ,
        \\A0,A0,A1,A1,A2,A2,F0,F1,8,1,true,5,1,A29,A210,TypeError,TypeError
        \\
    );
}

test "nip_catch fast exit restores handlers for returns through finally" {
    try helpers.expectPrints(
        \\var out=[];
        \\function f(i){ try { return i } finally { out.push("f"+i) } }
        \\function g(){ try { try { return 1 } finally { out.push("in") } } finally { out.push("out") } }
        \\function h(){ try { throw 1 } catch(e) { return e+1 } finally { out.push("h") } }
        \\function k(){ for (const x of [1,2]) { try { return x } finally { out.push("k") } } }
        \\function m(){ try { return 1 } finally { return 2 } }
        \\function n(){ try { try { return 1 } finally { throw new Error("e") } } catch(e) { return e.message } }
        \\out.push(f(1), g(), h(), k(), m(), n());
        \\print(out.join(","));
    ,
        \\f1,in,out,h,k,1,1,2,1,2,e
        \\
    );
}

test "array iterators over proxies and array-likes step natively with the same reads" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\var log=[]; var p=new Proxy([1,2,3],{get(t,k,r){ log.push(String(k)); return Reflect.get(t,k,r) }});
        \\for (const v of p) out.push(v); out.push(log.join(" "));
        \\log=[]; out.push([...p].join(), log.join(" "));
        \\var al={length:3,0:"a",2:"c"}; for (const v of Array.prototype.values.call(al)) out.push(v);
        \\var holey=[1,,3]; Array.prototype[1]="P"; for (const v of holey) out.push(v); delete Array.prototype[1];
        \\var acc=[1,2]; Object.defineProperty(acc,1,{get(){ out.push("g"); return 9 }}); for (const v of acc) out.push(v);
        \\var grow={length:1,0:"x"}; var it=Array.prototype.values.call(grow); for (const v of it){ out.push(v); if(grow.length<3){ grow[grow.length]="y"; grow.length++ } }
        \\for (const [k,v] of Array.prototype.entries.call({length:2,0:"e",1:"f"})) out.push(k+v);
        \\var big=new BigInt64Array([1n,2n]); for (const v of big) out.push(String(v));
        \\var rab=new ArrayBuffer(4,{maxByteLength:8}); var ta=new Uint8Array(rab); var it2=ta.values(); it2.next(); rab.resize(0); try{ it2.next() } catch(e){ out.push(JSON.stringify(it2.next())) }
        \\print(out.join("|"));
    ,
        \\1|2|3|Symbol(Symbol.iterator) length 0 length 1 length 2 length|1,2,3|Symbol(Symbol.iterator) length 0 length 1 length 2 length|a||c|1|P|3|1|g|9|x|y|y|0e|1f|1|2
        \\
    );
}

test "proxy ownKeys invariant walk is skipped only for unconstrained ordinary targets" {
    try helpers.expectPrints(
        \\var out=[];
        \\function t(target, keys){ try { return Object.keys(new Proxy(target,{ownKeys(){ return keys }})).join() } catch(e){ return e.name } }
        \\out.push(t({a:1,b:2},["a"]), t({a:1},["a","z"]));
        \\var nc={a:1}; Object.defineProperty(nc,"b",{value:2,configurable:false,enumerable:true}); out.push(t(nc,["a"]), t(nc,["b"]));
        \\var ni={}; Object.defineProperty(ni,0,{value:2,configurable:false,enumerable:true}); out.push(t(ni,[]), t(ni,["0"]));
        \\var ne=Object.preventExtensions({a:1}); out.push(t(ne,["a"]), t(ne,["a","x"]), t(ne,[]));
        \\var arr=[1]; out.push(t(arr,["0"]), t(arr,["0","length"]));
        \\var frozen=Object.freeze({q:1}); out.push(t(frozen,[]));
        \\var dense={}; dense[0]=1; dense[1]=2; out.push(t(dense,["1"]));
        \\print(out.join("|"));
    ,
        \\a|a|TypeError|b|TypeError|0|a|TypeError|TypeError|TypeError|0|TypeError|1
        \\
    );
}

test "Object.groupBy and Map.groupBy append groups directly and keep key semantics" {
    try helpers.expectPrints(
        \\var out=[];
        \\var items=[1,2,3,4,5,6];
        \\var o=Object.groupBy(items, x=>x%2?"odd":"even"); out.push(Object.getPrototypeOf(o), JSON.stringify(o), Object.keys(o).join());
        \\var n=Object.groupBy(items, x=>x%3); out.push(JSON.stringify(n));
        \\var m=Map.groupBy(items, x=>x%2); out.push(JSON.stringify([...m]));
        \\var z=Map.groupBy([-0,0,1], x=>x); out.push(z.size, Object.is([...z.keys()][0], 0));
        \\var sym=Symbol("s"); var g=Object.groupBy([1], ()=>sym); out.push(g[sym].join());
        \\try { Object.groupBy([1], ()=>{ throw new RangeError("t") }) } catch(e){ out.push(e.name) }
        \\var gen=function*(){ yield "a"; yield "bb" }; out.push(JSON.stringify(Object.groupBy(gen(), s=>s.length)), [...Map.groupBy(gen(), s=>s[0]).keys()].join());
        \\var proto=Object.groupBy(["__proto__"], x=>x); out.push(Object.keys(proto).join(), Array.isArray(proto.__proto__));
        \\print(out.join("|"));
    ,
        \\|{"odd":[1,3,5],"even":[2,4,6]}|odd,even|{"0":[3,6],"1":[1,4],"2":[2,5]}|[[1,[1,3,5]],[0,[2,4,6]]]|2|true|1|RangeError|{"1":["a"],"2":["bb"]}|a,b|__proto__|true
        \\
    );
}

test "Reflect.get answers chain data and array length directly and keeps receivers for getters" {
    try helpers.expectPrints(
        \\var out=[];
        \\class R{ constructor(){ this.n=1 } inc(){ return this.n+1 } get g(){ return this === recv ? "recv" : "other" } }
        \\var r=new R(), recv={};
        \\out.push(Reflect.get(r,"inc")===R.prototype.inc, Reflect.get(r,"g",recv), Reflect.get(r,"missing"), Reflect.get([1,2,3],"length"), Reflect.get([1,2],"length",{}), Reflect.get(r,"n"));
        \\var p=new Proxy(r,{}); out.push(Reflect.get(Object.create(p),"n"));
        \\var arr=[1]; Object.defineProperty(arr,"x",{get(){ return this.length }}); out.push(Reflect.get(arr,"x",[1,2,3]));
        \\out.push(Reflect.get(Object.create(null),"toString"), typeof Reflect.get({}, "toString"), Reflect.get(globalThis,"Math")===Math);
        \\var s=Symbol(); var o={[s]:5}; out.push(Reflect.get(Object.create(o),s));
        \\var h=new Proxy({}, {get(t,k,rc){ return k==="v" ? 7 : Reflect.get(t,k,rc) }}); out.push(Reflect.get(Object.create(h),"v"));
        \\print(out.join("|"));
    ,
        \\true|recv||3|2|1|1|3||function|true|5|7
        \\
    );
}

test "Reflect.get forwarding answers data in place and runs getters on the receiver" {
    try helpers.expectPrints(
        \\var out=[];
        \\class R{ constructor(){ this._c=1 } get c(){ return this === recv ? "recv" : this._c } get bad(){ throw new RangeError("g") } }
        \\var r=new R(), recv={_c:5};
        \\out.push(Reflect.get(r,"c"), Reflect.get(r,"c",recv), Reflect.get(r,"_c"), Reflect.get(r,"zz"));
        \\try { Reflect.get(r,"bad") } catch(e){ out.push(e.name, (e.stack||"").split("\n").length>1) }
        \\var h={get(t,k,rc){ return Reflect.get(t,k,rc) }}; var p=new Proxy(r,h); out.push(p.c, p._c);
        \\var o={get x(){ return Reflect.get(this, "y") }, y:3}; out.push(o.x);
        \\var g=Reflect.get; out.push(g(r,"c"));
        \\out.push(Reflect.get(r, {toString(){ return "c" }}), Reflect.get([7,8],0), Reflect.get([7,8],"1"), Reflect.get(r, Symbol.toStringTag));
        \\var native={get n(){ return 1 }}; Object.defineProperty(native,"m",{get: Math.random}); out.push(typeof Reflect.get(native,"m"));
        \\var bound=Object.defineProperty({}, "b", {get: function(){ return this.v }.bind({v:9})}); out.push(Reflect.get(bound,"b"));
        \\try { Reflect.get(1,"x") } catch(e){ out.push(e.name) }
        \\print(out.join("|"));
    ,
        \\1|recv|1||RangeError|true|1|1|3|1|1|7|8||number|9|TypeError
        \\
    );
}

test "BigInt toString and Symbol.for fast paths keep their results" {
    try helpers.expectPrints(
        \\var out=[];
        \\out.push((123456789012345678901234567890n).toString(), (-98765432109876543210n).toString(), (0n).toString(), (10n**19n).toString(), (10n**19n-1n).toString(), (2n**200n).toString().length, (255n).toString(16), (-35n).toString(36), (12345678901234567890123n).toString(7));
        \\var big=7n**400n; out.push(big.toString().length, big.toString().slice(0,10));
        \\out.push(Symbol.for("k")===Symbol.for("k"), Symbol.keyFor(Symbol.for("é")), Symbol.for("é")===Symbol.for("é"), Symbol.for(1)===Symbol.for("1"), Symbol.keyFor(Symbol.for()), Symbol.for({toString(){ return "obj" }})===Symbol.for("obj"));
        \\print(out.join("|"));
    ,
        \\123456789012345678901234567890|-98765432109876543210|0|10000000000000000000|9999999999999999999|61|ff|-z|121304151524523532150500663|339|1094500604|true|é|true|true|undefined|true
        \\
    );
}

test "default sort orders int32 elements by their strings without building them" {
    try helpers.expectPrints(
        \\var out=[];
        \\out.push([10,9,8,7,6,5,4,3,2,1,100,20].sort().join(), [-1,-10,2,-2,0,-0,1].sort().join(), [3,"10",1,"2",undefined,null,20].sort().join(), [1.5,1,10,-0.5,2].sort().join(), [2147483647,-2147483648,0,1e10].sort().join());
        \\var a=[]; for (let i=0;i<50;i++) a.push((i*37)%23-11); var b=a.slice().sort(); var c=a.slice().sort((x,y)=>String(x)<String(y)?-1:String(x)>String(y)?1:0); out.push(b.join()===c.join());
        \\var objs=[{k:1},{k:1}]; out.push([5,1,5,1].map((v,i)=>({v,i})).sort((x,y)=>0).map(o=>o.i).join());
        \\print(out.join("|"));
    ,
        \\1,10,100,2,20,3,4,5,6,7,8,9|-1,-10,-2,0,0,1,2|1,10,2,20,3,,|-0.5,1,1.5,10,2|-2147483648,0,10000000000,2147483647|true|0,1,2,3
        \\
    );
}

test "String replace and split call the intrinsic RegExp symbol methods directly and keep overrides" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\out.push("a-b-c".replace(/-/g,"+"), "a-b-c".replace(/-/,"+"), "a1b2".replace(/\d/g, d=>d*2), "a,b,,c".split(/,/).join("|"), "a1b2c".split(/\d/, 2).join("|"));
        \\var re=/x/g; re[Symbol.replace]=function(s,r){ return "own:"+s+r }; out.push("x".replace(re,"y"));
        \\var R2=class extends RegExp { [Symbol.split](s){ return ["sub",s] } }; out.push("q".split(new R2("q")).join());
        \\var orig=RegExp.prototype[Symbol.replace]; RegExp.prototype[Symbol.replace]=function(s,r){ return "patched" }; out.push("z".replace(/z/,"w")); RegExp.prototype[Symbol.replace]=orig;
        \\var re2=/b/g; re2.lastIndex=5; out.push("abcb".replace(re2,"_"), re2.lastIndex);
        \\var re3=/(?<n>\d)/g; out.push("a1".replace(re3,"[$<n>]"), "x".replaceAll(/x/g,"y"));
        \\print(out.join("|"));
    ,
        \\a+b+c|a+b-c|a2b4|a|b||c|a|b|own:xy|sub,q|patched|a_c_|0|a[1]|y
        \\
    );
}

test "ArrayBuffers up to the inline capacity keep byte, transfer and resize semantics" {
    try helpers.expectPrints(
        \\var out=[];
        \\for (const n of [0,1,31,32,33,64,127,128,129,256]) { var b=new ArrayBuffer(n); var u=new Uint8Array(b); if (n) { u[n-1]=7; u[0]=3 } out.push(b.byteLength+":"+(n?u[0]+u[n-1]:0)); }
        \\var f=new Float64Array(16); f[15]=2.5; out.push(f[15], f.buffer.byteLength);
        \\var t=new ArrayBuffer(100); new Uint8Array(t)[99]=9; var t2=t.transfer(200); out.push(t.detached, t2.byteLength, new Uint8Array(t2)[99]);
        \\var t3=new ArrayBuffer(120); var t4=t3.transfer(10); out.push(t4.byteLength);
        \\var r=new ArrayBuffer(16,{maxByteLength:256}); var rv=new Uint8Array(r); r.resize(200); rv[199]=5; out.push(rv.length, rv[199]); r.resize(8); out.push(rv.length);
        \\var s=new Uint8Array(100); s.set([1,2,3],97); out.push(s.slice(97).join(), Array.from(new Uint8Array(s.buffer,98,2)).join());
        \\var dv=new DataView(new ArrayBuffer(64)); dv.setFloat64(56, 1.25); out.push(dv.getFloat64(56));
        \\var sl=new Uint8Array(200).fill(4).buffer.slice(10,140); out.push(sl.byteLength, new Uint8Array(sl)[129]);
        \\print(out.join("|"));
    ,
        \\0:0|1:6|31:10|32:10|33:10|64:10|127:10|128:10|129:10|256:10|2.5|128|true|200|9|10|200|5|8|1,2,3|2,3|1.25|130|4
        \\
    );
}

test "String normalize leaves ASCII and NFC Latin-1 unchanged and still normalizes other forms" {
    try helpers.expectPrints(
        \\var s=""; for (let c=0;c<256;c++) s+=String.fromCharCode(c);
        \\var out=[];
        \\for (const f of ["NFC","NFD","NFKC","NFKD"]) { var n=s.normalize(f); var h=0; for (let i=0;i<n.length;i++) h=(h*31+n.charCodeAt(i))|0; out.push(f+":"+n.length+":"+h); }
        \\var a="hello world"; out.push(a.normalize("NFD")===a, a.normalize("NFKC")===a, "café".normalize().length, "café".normalize().length, "é".normalize("NFD").length);
        \\print(out.join("|"));
    ,
        \\NFC:256:452919424|NFD:309:373111688|NFKC:266:1341976624|NFKD:319:595442136|true|true|4|4|2
        \\
    );
}

test "native consumers step user iterators through one call site with protocol order kept" {
    try helpers.expectPrints(
        \\var out=[];
        \\class It{ constructor(n){ this.i=0; this.n=n } [Symbol.iterator](){ return this } next(){ return this.i<this.n ? {value:this.i++, done:false} : {value:undefined, done:true} } }
        \\out.push([...new It(3)].join(), Array.from(new It(3), x=>x*2).join(), new Set(new It(3)).size, JSON.stringify(Object.fromEntries({ [Symbol.iterator]() { let i=0; return { next(){ return i<2 ? {value:["k"+i, i++], done:false} : {done:true} } } } })));
        \\out.push(JSON.stringify(Object.groupBy(new It(4), x=>x%2)), [...Map.groupBy(new It(4), x=>x%2).keys()].join());
        \\var log=[]; var g={ [Symbol.iterator](){ return this }, next(){ log.push("n"); return { get done(){ log.push("d"); return log.length>6 }, get value(){ log.push("v"); return 1 } } } };
        \\out.push([...g].length, log.join(""));
        \\var bad={ [Symbol.iterator](){ return { next(){ return 5 } } } }; try { [...bad] } catch(e){ out.push(e.name) }
        \\var thrower={ [Symbol.iterator](){ return { next(){ throw new RangeError("x") }, return(){ out.push("ret") } } } }; try { Array.from(thrower) } catch(e){ out.push(e.name) }
        \\print(out.join("|"));
    ,
        \\0,1,2|0,2,4|3|{"k0":0,"k1":1}|{"0":[0,2],"1":[1,3]}|0,1|2|ndvndvnd|TypeError|RangeError
        \\
    );
}

test "yield* over builtin iterators steps natively and hands on equivalent result objects" {
    try helpers.expectPrints(
        \\var out=[];
        \\function* g(x){ const r = yield* x; out.push("r:"+r) }
        \\out.push([...g([1,2])].join(), [...g(new Set([3,4]))].join(), [...g("ab")].join(), [...g(new Int8Array([5]))].join(), [...g(new Map([[1,2]]).values())].join());
        \\var it=g([7,8]); var a=it.next(), b=it.next(), c=it.next(); out.push(JSON.stringify([a,b,c]), Object.getPrototypeOf(a)===Object.prototype, Object.keys(a).join());
        \\var it2=g([1]); it2.next(); out.push(JSON.stringify(it2.next(99)));
        \\var it3=g([1,2,3]); it3.next(); out.push(JSON.stringify(it3.return(5)));
        \\out.push([...g([1,2].values().map(x=>x*10))].join());
        \\print(out.join("|"));
    ,
        \\r:undefined|r:undefined|r:undefined|r:undefined|r:undefined|1,2|3,4|a,b|5|2|r:undefined|[{"value":7,"done":false},{"value":8,"done":false},{"done":true}]|true|value,done|r:undefined|{"done":true}|{"value":5,"done":true}|r:undefined|10,20
        \\
    );
}

test "arithmetic on Booleans beside int32 takes the int arm with JS results" {
    try helpers.expectPrints(
        \\var t=true, f=false, out=[];
        \\out.push(t+1, 1+t, t+t, f-1, t*5, t/f, f/f, t%f, -1%t, t<<3, 5>>t, -8>>>t, t&3, t|4, t^t, 2147483647+t, t-f, f*-1, Object.is(f*-1,-0), t+"x", "x"+f, t+1.5, t+null, t+undefined, t+[], t+{});
        \\var n=0; for (let i=0;i<10;i++) n+=(i&1)===0; out.push(n);
        \\print(out.join("|"));
    ,
        \\2|2|2|-1|5|Infinity|NaN|NaN|0|8|2|2147483644|1|5|0|2147483648|1|0|true|truex|xfalse|2.5|1|NaN|true|true[object Object]|5
        \\
    );
}

test "bitwise not of doubles and Booleans and null arithmetic keep JS results" {
    try helpers.expectPrints(
        \\var out=[];
        \\out.push(~1.7, ~-1.7, ~~4294967297.5, ~NaN, ~Infinity, ~-0, ~true, ~false, ~~-2147483649.9, ~"5", ~null, ~undefined, ~{valueOf(){ return 3.9 }});
        \\out.push(1+null, null+null, null*5, null-true, null/null, 7%null, null<<2, null|1, "a"+null, null+"a", 2147483647+null, null+undefined);
        \\print(out.join("|"));
    ,
        \\-2|0|1|-1|-1|-1|-2|-1|2147483647|-6|-1|-1|-4|1|0|0|-1|NaN|NaN|0|1|anull|nulla|2147483647|NaN
        \\
    );
}

test "call and apply on native targets keep results, errors and coercions" {
    try helpers.expectPrints(
        \\var out=[];
        \\out.push(Math.max.apply(null,[3,1,4]), Math.max.apply(null,[]), Math.min.apply(Math,[2,"1"]), String.fromCharCode.apply(null,[104,105]), Math.abs.call(null,-5), String.prototype.charCodeAt.call("abc",1), String.prototype.toUpperCase.call("ab"), Math.max.call(null,1,{valueOf(){ return 9 }}));
        \\var big=[]; for (let i=0;i<40;i++) big.push(i); out.push(Math.max.apply(null,big));
        \\function f(){ return Math.max.apply(null, arguments) } out.push(f(4,8,2));
        \\try { String.prototype.charCodeAt.call(null,0) } catch(e){ out.push(e.name) }
        \\out.push(Math.hypot.apply(null,[3,4]), Array.prototype.push.apply([1],[2,3]), Math.max.apply(null, undefined));
        \\print(out.join("|"));
    ,
        \\4|-Infinity|1|hi|5|98|AB|9|39|8|TypeError|5|3|-Infinity
        \\
    );
}

test "bound native functions call their target with bound this and arguments" {
    try helpers.expectPrints(
        \\var out=[];
        \\var f=Math.max.bind(null,5); out.push(f(3), f(9), f());
        \\var g=String.prototype.slice.bind("hello"); out.push(g(1,3), g());
        \\var h=Array.prototype.join.bind([1,2],"-"); out.push(h());
        \\var k=Object.prototype.hasOwnProperty.bind({a:1}); out.push(k("a"), k("b"));
        \\var j=JSON.stringify.bind(JSON); out.push(j({x:1}));
        \\var thrower=String.prototype.charAt.bind(null); try { thrower(0) } catch(e){ out.push(e.name, (e.stack||"").split("\n")[0]) }
        \\var nested=Math.min.bind(null,1).bind(null,2); out.push(nested(0));
        \\var callBound=Function.prototype.call.bind(Math.abs); out.push(callBound(null,-3));
        \\print(out.join("|"));
    ,
        \\5|9|5|el|hello|1-2|true|false|{"x":1}|TypeError|    at charAt (native)|0|3
        \\
    );
}

test "array element copies take present dense elements directly and keep holes, getters and defines" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\class A extends Array{} var a=A.from([1,2,3,4,5]);
        \\var s=a.slice(1,4); out.push(s instanceof A, s.join(), s.length);
        \\var holey=[1,,3]; out.push(JSON.stringify(holey.slice()), 1 in holey.slice());
        \\Array.prototype[1]="P"; out.push(holey.slice().join()); delete Array.prototype[1];
        \\var acc=[1,2,3]; Object.defineProperty(acc,1,{get(){ return 9 }}); out.push(acc.slice().join());
        \\class B extends Array{ constructor(n){ super(n); Object.defineProperty(this,0,{value:"locked",writable:false,configurable:false}) } }
        \\try { B.from([1,2]).slice(0) } catch(e){ out.push(e.name) }
        \\out.push([1,2,3].splice(1,1).join(), [1,2].concat([3,,5]).length, A.from([1,2]).concat([3]).join());
        \\var p=new Proxy([7,8],{}); out.push(Array.prototype.slice.call(p).join());
        \\print(out.join("|"));
    ,
        \\true|2,3,4|3|[1,null,3]|false|1,P,3|1,9,3|TypeError|2|5|1,2,3|7,8
        \\
    );
}

test "global undefined reads constantly and local, eval and with bindings still shadow it" {
    try helpers.expectPrintsFresh(
        \\var out=[];
        \\function f(a,b){ return [a===undefined, b===undefined, typeof undefined, undefined] } out.push(f(1).join());
        \\function g(undefined){ return undefined } out.push(g(5));
        \\function h(){ var undefined = 7; return undefined } out.push(h());
        \\function k(){ eval("var undefined = 3"); return undefined } out.push(k());
        \\with ({undefined: 9}) { out.push(undefined) }
        \\var undefined = 4; out.push(undefined, globalThis.undefined);
        \\(function(){ "use strict"; out.push(undefined === void 0) })();
        \\try { Object.defineProperty(globalThis, "undefined", {value: 1}) } catch(e){ out.push(e.name) }
        \\out.push(undefined);
        \\print(out.join("|"));
    ,
        \\false,true,undefined,|5|7|3|9|||true|TypeError|
        \\
    );
}

test "a BigInt dividend smaller than a heap divisor is its own remainder" {
    try helpers.expectPrints(
        \\const P = 2n ** 255n - 19n;
        \\const out = [];
        \\for (const a of [0n, 5n, -5n, P - 1n, -(P - 1n), 2n ** 200n, -(2n ** 64n), P, -P, P + 1n, 2n * P - 1n]) {
        \\  out.push(String(a % P === (a - (a / P) * P)), String(a / P), String(a % -P));
        \\}
        \\out.push(String(3n % (2n ** 64n)), String(-(2n ** 64n - 1n) / (2n ** 64n)), String((2n ** 64n) % (2n ** 64n)));
        \\print(out.join(","));
    ,
        \\true,0,0,true,0,5,true,0,-5,true,0,57896044618658097711785492504343953926634992332820282019728792003956564819948,true,0,-57896044618658097711785492504343953926634992332820282019728792003956564819948,true,0,1606938044258990275541962092341162602522202993782792835301376,true,0,-18446744073709551616,true,1,0,true,-1,0,true,1,1,true,1,57896044618658097711785492504343953926634992332820282019728792003956564819948,3,0,0
        \\
    );
}

test "URI decoding writes Latin-1 text directly and falls back to UTF-8 past U+00FF" {
    try helpers.expectPrints(
        \\const out = [];
        \\const samples = ["héllo wörld/?&=", "plain ascii text with spaces", "日本語テキスト", "emoji 😀 mix é", "ÿĀ", "a%b", "x".repeat(300) + "é" + "y".repeat(50), "€uro", "#;/?:@&=+$,"];
        \\for (const t of samples) {
        \\  const long = t.repeat(40);
        \\  for (const s of [encodeURIComponent(long), encodeURI(long)]) {
        \\    out.push(decodeURIComponent(s) === long, decodeURI(s).length);
        \\  }
        \\}
        \\for (const bad of ["%", "%zz", "%C3", "%C3%28", "%E0%80%80", "%ED%A0%80", "%F8%80%80%80%80", "%C3%A9%", "a".repeat(200) + "%C3", "a".repeat(200) + "%E2%82", "é".repeat(0) + "%c3%a9".repeat(100) + "%"]) {
        \\  try { out.push(decodeURIComponent(bad).length); } catch (e) { out.push(e.name + ":" + e.message); }
        \\  try { out.push(decodeURI(bad).length); } catch (e) { out.push(e.name + ":" + e.message); }
        \\}
        \\out.push(decodeURI("%23%3B" + "a".repeat(200)).slice(0, 8), decodeURIComponent("%23%3B" + "a".repeat(200)).slice(0, 4));
        \\print(out.join(","));
    ,
        \\true,920,true,600,true,1120,true,1120,true,280,true,280,true,560,true,560,true,80,true,80,true,120,true,120,true,14040,true,14040,true,160,true,160,true,1320,true,440,URIError:expecting hex digit,URIError:expecting hex digit,URIError:expecting hex digit,URIError:expecting hex digit,URIError:expecting %,URIError:expecting %,URIError:malformed UTF-8,URIError:malformed UTF-8,URIError:malformed UTF-8,URIError:malformed UTF-8,URIError:malformed UTF-8,URIError:malformed UTF-8,URIError:malformed UTF-8,URIError:malformed UTF-8,URIError:expecting hex digit,URIError:expecting hex digit,URIError:expecting %,URIError:expecting %,URIError:expecting %,URIError:expecting %,URIError:expecting hex digit,URIError:expecting hex digit,%23%3Baa,#;aa
        \\
    );
}

test "a finished compilation keeps its arena for the next one, released at teardown" {
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    var output_buffer: [64]u8 = undefined;
    var stream = std.Io.Writer.fixed(&output_buffer);
    _ = try js.evalWithOutput(
        \\let t = 0;
        \\for (let i = 0; i < 20; i++) t += new Function("a", "return a + " + i)(1) + eval("i * 2");
        \\print(t);
    , &stream);
    try std.testing.expect(js.runtime.execution.spare_compile_arena != null);
    try std.testing.expectEqualStrings("590\n", stream.buffered());
}

test "a long source resolves every repeated identifier to its own binding" {
    try helpers.expectPrints(
        \\let src = "";
        \\for (let i = 0; i < 600; i++) src += "var v" + i + " = " + i + "; var w" + (i * 7 % 600) + "x = v" + i + " * 2;\n";
        \\src += "var total = 0;"; for (let i = 0; i < 600; i++) src += "total += v" + i + " + w" + i + "x;";
        \\src += "total;";
        \\print(src.length > 4096, eval(src), typeof v599, w0x);
    ,
        \\true 539100 number 0
        \\
    );
}

test "JSON.parse revivers that hand values back leave unchanged properties alone" {
    try helpers.expectPrints(
        \\const out = [];
        \\const src = JSON.stringify({ a: 1, b: [1, 2, { c: "x" }], d: { e: null, f: true }, g: "s" });
        \\out.push(JSON.stringify(JSON.parse(src, (k, v) => v)));
        \\out.push(JSON.stringify(JSON.parse(src, function (k, v) { if (k === "a") Object.defineProperty(this, "a", { writable: false }); return v; })));
        \\out.push(JSON.stringify(JSON.parse(src, function (k, v) { if (k === "c") return 5; return v; })));
        \\out.push(JSON.stringify(JSON.parse(src, function (k, v, ctx) { return typeof v === "number" ? ctx.source + "!" : v; })));
        \\const seen = []; JSON.parse("[1,[2,3],{\"x\":4}]", function (k, v, ctx) { seen.push(k + ":" + JSON.stringify(Object.getOwnPropertyDescriptors(ctx))); if (k === "0" && Array.isArray(this)) Object.freeze(this); return v; }); out.push(seen.join("|"));
        \\const r = JSON.parse("{\"p\":1,\"q\":2}", function (k, v) { if (k === "p") { Object.defineProperty(this, "q", { value: 2, writable: false, configurable: true }); } return v; });
        \\out.push(JSON.stringify(Object.getOwnPropertyDescriptor(r, "q")));
        \\out.push(JSON.stringify(JSON.parse("[0,-0,1]", (k, v) => (Object.is(v, -0) ? 0 : v))));
        \\print(out.join("\n"));
    ,
        \\{"a":1,"b":[1,2,{"c":"x"}],"d":{"e":null,"f":true},"g":"s"}
        \\{"a":1,"b":[1,2,{"c":"x"}],"d":{"e":null,"f":true},"g":"s"}
        \\{"a":1,"b":[1,2,{"c":5}],"d":{"e":null,"f":true},"g":"s"}
        \\{"a":"1!","b":["1!","2!",{"c":"x"}],"d":{"e":null,"f":true},"g":"s"}
        \\0:{"source":{"value":"1","writable":true,"enumerable":true,"configurable":true}}|0:{"source":{"value":"2","writable":true,"enumerable":true,"configurable":true}}|1:{"source":{"value":"3","writable":true,"enumerable":true,"configurable":true}}|1:{}|x:{"source":{"value":"4","writable":true,"enumerable":true,"configurable":true}}|2:{}|:{}
        \\{"value":2,"writable":true,"enumerable":true,"configurable":true}
        \\[0,0,1]
        \\
    );
}

test "a throw closes exactly the for-of records it unwinds, and only those" {
    try helpers.expectPrints(
        \\const out = [];
        \\function it(name) { let i = 0; return { [Symbol.iterator]() { return this; }, next() { return { value: i++, done: i > 5 }; }, return() { out.push("close " + name); return {}; } }; }
        \\try { for (const a of it("outer")) { for (const b of it("inner")) { if (b == 1) throw "x"; } } } catch (e) { out.push("caught " + e); }
        \\for (let r = 0; r < 3; r++) { try { throw r; } catch (e) { out.push("plain " + e); } }
        \\try { for (const a of it("one")) { try { throw "y"; } catch (e) { out.push("inner catch " + e); } if (a == 1) throw "z"; } } catch (e) { out.push("caught " + e); }
        \\function* g() { try { yield 1; } finally { out.push("gen finally"); } }
        \\try { for (const v of g()) throw "w"; } catch (e) { out.push("caught " + e); }
        \\print(out.join("\n"));
    ,
        \\close inner
        \\close outer
        \\caught x
        \\plain 0
        \\plain 1
        \\plain 2
        \\inner catch y
        \\inner catch y
        \\close one
        \\caught z
        \\gen finally
        \\caught w
        \\
    );
}

test "String.prototype.normalize forms over Latin-1, wide and astral text" {
    try helpers.expectPrints(
        \\const out = [];
        \\for (const s of ["café", "Å", "Å", "ﬁ", "한국어", "😀é", "x".repeat(3000) + "é", "ȩ́", ""]) {
        \\  for (const f of [undefined, "NFC", "NFD", "NFKC", "NFKD"]) {
        \\    const r = f === undefined ? s.normalize() : s.normalize(f);
        \\    out.push(r.length + ":" + [...r].slice(0, 4).map(c => c.codePointAt(0).toString(16)).join("."));
        \\  }
        \\}
        \\try { "a".normalize("nfc"); } catch (e) { out.push(e.name); }
        \\try { "a".normalize(("N" + "FC").padEnd(4)); } catch (e) { out.push(e.name); }
        \\out.push("a".normalize({ toString() { return "NF" + "D"; } }));
        \\out.push("é".normalize("NFD").length, "é".normalize(String.fromCharCode(0x4e, 0x46, 0x44)).length);
        \\print(out.join(" "));
    ,
        \\4:63.61.66.e9 4:63.61.66.e9 5:63.61.66.65 4:63.61.66.e9 5:63.61.66.65 1:c5 1:c5 2:41.30a 1:c5 2:41.30a 1:c5 1:c5 2:41.30a 1:c5 2:41.30a 1:fb01 1:fb01 1:fb01 2:66.69 2:66.69 3:d55c.ad6d.c5b4 3:d55c.ad6d.c5b4 8:1112.1161.11ab.1100 3:d55c.ad6d.c5b4 8:1112.1161.11ab.1100 3:1f600.e9 3:1f600.e9 4:1f600.65.301 3:1f600.e9 4:1f600.65.301 3001:78.78.78.78 3001:78.78.78.78 3002:78.78.78.78 3001:78.78.78.78 3002:78.78.78.78 2:229.301 2:229.301 3:65.327.301 2:229.301 3:65.327.301 0: 0: 0: 0: 0: RangeError RangeError a 2 2
        \\
    );
}

test "lexical bindings keep every temporal-dead-zone error once proved checks are elided" {
    try helpers.expectPrints(
        \\const out = [];
        \\function t(name, f) { try { out.push(name + ":" + f()); } catch (e) { out.push(name + ":" + e.constructor.name); } }
        \\t("before", () => { x; let x = 1; return x; });
        \\t("after", () => { let x = 1; return x + 1; });
        \\t("self", () => { let x = x + 1; return x; });
        \\t("switch", () => { switch (2) { case 1: let y = 5; case 2: return y; } });
        \\t("switch2", () => { switch (1) { case 1: let y = 5; case 2: return y; } });
        \\t("loop", () => { let s = 0; for (let i = 0; i < 5; i++) { s += i; } return s; });
        \\t("loopuse", () => { for (let k = 0; k < 2; k++) { if (k) return z; let z = k; } });
        \\t("cond", (c = false) => { if (c) { var g = 1; } let w; if (c) w = 1; return w; });
        \\t("condinit", () => { let q; return q; });
        \\t("tdzassign", () => { a = 1; let a; return a; });
        \\t("try", () => { let v; try { v = 1; throw 0; } catch (e) { return v; } });
        \\t("trytdz", () => { try { throw 0; let v = 1; } catch (e) { return typeof e; } });
        \\t("finally", () => { let r = 1; try { return r; } finally { r = 2; } });
        \\t("closure", () => { const f = () => m; let m = 3; return f(); });
        \\t("closuretdz", () => { const f = () => m; f(); let m = 3; });
        \\t("destr", () => { let [a, b = a] = [1]; return a + b; });
        \\t("destrtdz", () => { let [a = b, b] = [undefined, 2]; return a; });
        \\t("label", () => { l: { break l; let n = 1; } return 1; });
        \\t("const", () => { const c = 4; let d = c * 2; d++; d += c; return d; });
        \\t("nested", () => { let s = ""; for (const a of [1, 2]) { for (let b = 0; b < 2; b++) { s += a + b; } } return s; });
        \\t("gen", () => { function* g() { let x = 1; yield x; x++; yield x; } return [...g()].join(); });
        \\t("classtdz", () => { new C(); class C {} });
        \\t("whileinit", () => { let n = 0; while (n < 3) { let k = n * 2; n += 1; if (k > 2) return k; } });
        \\t("deadinit", () => { if (false) { let u = 1; } return typeof u; });
        \\print(out.join("\n"));
    ,
        \\before:ReferenceError
        \\after:2
        \\self:ReferenceError
        \\switch:ReferenceError
        \\switch2:5
        \\loop:10
        \\loopuse:ReferenceError
        \\cond:undefined
        \\condinit:undefined
        \\tdzassign:ReferenceError
        \\try:1
        \\trytdz:number
        \\finally:1
        \\closure:3
        \\closuretdz:ReferenceError
        \\destr:2
        \\destrtdz:ReferenceError
        \\label:1
        \\const:13
        \\nested:1223
        \\gen:1,2
        \\classtdz:ReferenceError
        \\whileinit:4
        \\deadinit:undefined
        \\
    );
}

test "for-of bindings and exits keep their temporal-dead-zone errors" {
    try helpers.expectPrints(
        \\const out = [];
        \\function t(f) { try { out.push(f()); } catch (e) { out.push(e.constructor.name); } }
        \\t(() => { let s = 0; for (const x of [1, 2, 3]) s += x; return s; });
        \\t(() => { for (const x of [1]) { if (x) return y; } let y = 1; });
        \\t(() => { let s = 0; for (let i = 0; i < 3; i++) { if (i == 2) return s + z; s += i; } let z = 9; });
        \\t(() => { let n = 0; while (true) { n++; if (n > 2) break; } return n; });
        \\t(() => { lbl: for (let i = 0; i < 3; i++) { for (const j of [i]) { if (j == 1) continue lbl; } } return w; let w; });
        \\print(out.join(","));
    ,
        \\6,ReferenceError,ReferenceError,3,ReferenceError
        \\
    );
}

test "BigInt relational and equality operators compare heap and short BigInts numerically" {
    try helpers.expectPrintsFresh(
        \\var big = 2n ** 200n, neg = -(2n ** 130n), out = [];
        \\for (var [a, b] of [[big, 0n], [0n, big], [neg, -1n], [-1n, neg], [big, big + 0n], [neg, big], [5n, 5n], [-(2n ** 64n), -(2n ** 64n) - 1n]])
        \\  out.push([a < b, a <= b, a > b, a >= b, a == b, a != b, a === b, a !== b].map(Number).join(""));
        \\out.push(big >= 0 ? "num" : "x", big < "1" ? "x" : "str", neg < -1 ? "num" : "x");
        \\print(out.join("|"));
    ,
        \\00110101|11000101|11000101|00110101|01011010|11000101|01011010|00110101|num|str|num
        \\
    );
}

test "Generator functions called plainly and as methods bind this and run parameter defaults at the call" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\function* plain(a, b = a + 1) { yield this === globalThis; yield a + b; }
        \\var o = { k: 7, *m(x) { yield this.k + x; } };
        \\function* strict() { "use strict"; yield this; }
        \\function* bad(a = (() => { throw new RangeError("param"); })()) { yield 1; }
        \\out.push([...plain(1)].join(","), [...o.m(2)].join(","), String([...strict()][0]));
        \\try { bad(); out.push("no throw"); } catch (e) { out.push(e.name); }
        \\var g = plain(5); out.push(typeof g.next, Object.getPrototypeOf(g) === plain.prototype);
        \\print(out.join("|"));
    ,
        \\true,3|9|undefined|RangeError|function|true
        \\
    );
}

test "Adding two string literals folds to one literal without changing results" {
    try helpers.expectPrintsFresh(
        \\var x = "X", c = false, out = [];
        \\out.push("a" + "b", "a" + "b" + 1, 1 + "a" + "b", x + "a" + "b", ("a" + "b").length, "1" + "2", typeof ("1" + "2"), "1" + "2" === "12");
        \\out.push(("\uD83D" + "\uDE00") === "\u{1F600}", ("\uD83D" + "\uDE00").length, (c ? x : "a") + "b", (true ? x : "a") + "b", "a" + (c ? x : "b"));
        \\out.push("日本" + "語", "" + "", ("" + "").length, "a" + "b" * 2, `t` + "u", "a" + "b" + "c" + "d");
        \\var o = { ["k" + "1"]: 1 }; out.push(Object.keys(o)[0], "__proto" + "__" in {});
        \\print(out.join("|"));
    ,
        \\ab|ab1|1ab|Xab|2|12|string|true|true|2|ab|Xb|ab|日本語||0|aNaN|tu|abcd|k1|true
        \\
    );
}

test "Generator [Symbol.iterator] methods start for-of, spread and yield* with their receiver" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\class T { constructor(v, k) { this.v = v; this.k = k; } *[Symbol.iterator]() { yield this.v; yield* this.k ?? []; } }
        \\var t = new T(1, new T(2, new T(3)));
        \\out.push([...t].join(","));
        \\for (const x of t) out.push(x);
        \\var o = { *[Symbol.iterator](a = 5) { yield a; yield this === o; } };
        \\out.push([...o].join(","), Array.from(o).length);
        \\function* g() { yield* o; } out.push([...g()].join(","));
        \\print(out.join("|"));
    ,
        \\1,2,3|1|2|3|5,true|2|5,true
        \\
    );
}

test "yield* over builtin iterators steps them without resuming the delegating generator" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\function* g(src) { var r = yield* src; out.push("ret:" + r); return "end"; }
        \\var it = g([1, 2, 3]);
        \\var a = it.next(), b = it.next();
        \\out.push(JSON.stringify(a), JSON.stringify(b), a !== b, JSON.stringify(it.next()), JSON.stringify(it.next()), JSON.stringify(it.next()));
        \\out.push([...g(new Map([[1, "a"], [2, "b"]]))].map(String).join(";"), [...g("xy")].join(""), [...g(new Set([5, 6]).values())].join(""));
        \\var arr = [1, 2, 3]; var mutated = []; for (const x of g(arr)) { mutated.push(x); if (x === 1) arr.push(9); } out.push(mutated.join(","));
        \\var p = new Proxy([1, 2, 3], { get(t, k) { if (k === "1") throw new Error("trap"); return Reflect.get(t, k); } });
        \\function* h() { try { yield* p; } catch (e) { out.push("caught " + e.message); yield "after"; } }
        \\out.push([...h()].join(","));
        \\var re = g([1, 2]); re.next(); try { (function* () { yield* [0]; })(); } catch (e) {}
        \\function* self() { yield* [1, 2]; } var s = self(); out.push(s.next().value, s.return(7).value, JSON.stringify(s.next()));
        \\print(out.join("|"));
    ,
        \\ret:undefined|{"value":1,"done":false}|{"value":2,"done":false}|true|{"value":3,"done":false}|{"value":"end","done":true}|{"done":true}|ret:undefined|ret:undefined|ret:undefined|1,a;2,b|xy|56|ret:undefined|1,2,3,9|caught trap|1,after|1|7|{"done":true}
        \\
    );
}

test "Nested yield* chains deliver each delegate's return value under for-of, spread and next" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\function* leaf(n) { for (let i = 0; i < n; i++) yield i; return "leaf" + n; }
        \\function* mid(n) { const r = yield* leaf(n); out.push(r); return r + "!"; }
        \\function* top() { const r = yield* mid(2); out.push(r); const s = yield* mid(0); out.push(s); }
        \\for (const x of top()) out.push(x);
        \\out.push([...top()].length);
        \\var it = top(); out.push(JSON.stringify(it.next()), JSON.stringify(it.next()), JSON.stringify(it.next()));
        \\function* thrower() { yield 1; throw new Error("boom"); }
        \\function* wrap() { try { yield* thrower(); } catch (e) { out.push("w:" + e.message); } }
        \\for (const x of wrap()) out.push(x);
        \\print(out.join("|"));
    ,
        \\0|1|leaf2|leaf2!|leaf0|leaf0!|leaf2|leaf2!|leaf0|leaf0!|2|leaf2|leaf2!|leaf0|leaf0!|{"value":0,"done":false}|{"value":1,"done":false}|{"done":true}|1|w:boom
        \\
    );
}

test "Spreading a string steps its pristine iterator and honors overridden ones" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\out.push([..."abc"].join(","), [..."a\u{1F600}b"].length, [..."\uD800x\uDC00"].length, [1, ..."xy", 2].join(""), [..."", ...""].length);
        \\function f() { return arguments.length + ":" + Array.prototype.join.call(arguments, ""); } out.push(f(..."héllo"));
        \\var sp = Object.getPrototypeOf(""[Symbol.iterator]()), orig = sp.next;
        \\sp.next = function () { var r = orig.call(this); if (!r.done) r.value = r.value.toUpperCase(); return r; };
        \\out.push([..."ab"].join("")); sp.next = orig;
        \\var o = String.prototype[Symbol.iterator]; String.prototype[Symbol.iterator] = function* () { yield "z"; };
        \\out.push([..."ab"].join("")); String.prototype[Symbol.iterator] = o;
        \\out.push([...new String("qr")].join(""), [..."日本語"].length);
        \\print(out.join("|"));
    ,
        \\a,b,c|3|3|1xy2|0|5:héllo|AB|z|qr|3
        \\
    );
}

test "A generator's first next ignores its argument and later ones deliver theirs" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\function* g(a) { const x = yield a; out.push("x=" + x); const y = yield x * 2; return y; }
        \\var it = g(3); out.push(JSON.stringify(it.next(99)), JSON.stringify(it.next(5)), JSON.stringify(it.next(7)), JSON.stringify(it.next()));
        \\function* h() { try { yield 1; } finally { out.push("fin"); } }
        \\var i2 = h(); out.push(JSON.stringify(i2.return(4)), JSON.stringify(i2.next()));
        \\var i3 = h(); i3.next(); out.push(JSON.stringify(i3.return(6)));
        \\var i4 = h(); try { i4.throw(new Error("e")); } catch (e) { out.push("t:" + e.message); } out.push(JSON.stringify(i4.next()));
        \\print(out.join("|"));
    ,
        \\x=5|{"value":3,"done":false}|{"value":10,"done":false}|{"value":7,"done":true}|{"done":true}|{"value":4,"done":true}|{"done":true}|fin|{"value":6,"done":true}|t:e|{"done":true}
        \\
    );
}

test "Long character classes answer ASCII from a bitmap and the rest from their ranges" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\var cases = [[/\p{L}+/u, "héllo wörld Ωμέγα 123"], [/[a-fA-F0-9_é一-鿿]+/, "zzé4e文字x"], [/[^a-cx-zĀ-Ȁ]+/, "abcDEFĀxyz"], [/\p{ID_Start}\p{ID_Continue}*/u, "  _foo$bar9 𝒳yz"], [/[\x00-\x1f\x7f-\x9f ]/, "ok\x85x"], [/(?<=\p{Lu})\p{Ll}+/u, "abcDef"], [/[\wÀ-ɏ]+$/, "naïve café"], [/[\p{N}\p{P}]+/u, "ab…12,3!"], [/x[A-Zа-я\u{1F600}-\u{1F64F}]+/u, "xAбя😀z"], [/[0-9a-zΑ-ω]{2,}/g, "a1 β Ωω zz"]];
        \\for (const [re, s] of cases) { const m = s.match(re); out.push(m ? JSON.stringify(m.slice(0)) + (m.index ?? "") : "null"); }
        \\out.push(/^[\p{L}\p{N}]+$/u.test("abc123é"), /^[\p{L}\p{N}]+$/u.test("abc-"), "a,b;c".split(/[,;、，]/).length);
        \\print(out.join("|"));
    ,
        \\["héllo"]0|["é4e文字"]2|["DEF"]3|["foo"]3|[""]2|["ef"]4|["café"]6|["…12,3!"]2|["xAбя😀"]0|["a1","Ωω","zz"]|true|false|3
        \\
    );
}

test "Exponentiation of two Numbers keeps the generic path's values and encoding" {
    try helpers.expectPrintsFresh(
        \\var x = 3, h = 0.5, n = -2, z = 0, nz = -0, two = 2, inf = Infinity, nan = NaN, s = "3";
        \\var r = [two ** 10, 10 ** (x + 1), x ** h, n ** 3, n ** h, two ** -1, z ** -1, nz ** -1, nz ** 3, nan ** 0, 1 ** inf, two ** 31, two ** 53, 1.5 ** two, 4 ** h, s ** two];
        \\var out = r.map(function (v) { return Object.is(v, -0) ? "-0" : String(v); }).join(",");
        \\var i = 0; for (var k = 0; k < 3; k++) i += two ** k;
        \\print(out + "|" + (1 / (nz ** 1)) + "|" + i + "|" + (2.5 ** two) + "|" + (10n ** 3n));
    ,
        \\1024,10000,1.7320508075688772,-8,NaN,0.5,Infinity,-Infinity,-0,1,NaN,2147483648,9007199254740992,2.25,2,9|-Infinity|7|6.25|1000
        \\
    );
}

test "Named properties added to arrays and Array subclasses are ordinary; length stays exotic" {
    try helpers.expectPrintsFresh(
        \\"use strict";
        \\var out = [];
        \\class M extends Array { constructor(n) { super(n); this.rows = n; this.cols = 2; } }
        \\var m = new M(3); m.rows = 5; out.push(m.length, m.rows, m.cols, Object.keys(m).join(), JSON.stringify(Object.getOwnPropertyDescriptor(m, "cols")));
        \\var a = [1, 2]; a.tag = "t"; a.length = 1; out.push(a.length, a.tag, Object.keys(a).join());
        \\function setLen(o) { o.length = 0; return o.length; }
        \\out.push(setLen([1, 2, 3]), setLen(new M(2)));
        \\var f = [1]; Object.preventExtensions(f);
        \\try { f.x = 1; out.push("no throw"); } catch (e) { out.push(e.constructor.name, f.x); }
        \\var log = [];
        \\class S extends Array { set hook(v) { log.push(v); } }
        \\var s = new S(); s.hook = 7; out.push(log.join(), Object.prototype.hasOwnProperty.call(s, "hook"));
        \\Object.defineProperty(Array.prototype, "ro", { value: 1, writable: false, configurable: true });
        \\try { [].ro = 2; out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
        \\delete Array.prototype.ro;
        \\var b = []; b["1e3"] = 1; b.x10 = 2; out.push(b.length, Object.keys(b).join());
        \\print(out.join("|"));
    ,
        \\3|5|2|rows,cols|{"value":2,"writable":true,"enumerable":true,"configurable":true}|1|t|0,tag|0|0|TypeError||7|false|TypeError|0|1e3,x10
        \\
    );
}

test "BigInt division by a one-limb divisor past the short range truncates and keeps the dividend's sign" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\var vals = [0n, 1n, -1n, 7n, -7n, 2n ** 47n - 1n, 2n ** 47n, -(2n ** 47n), 2n ** 63n + 5n, -(2n ** 63n) - 5n, 2n ** 64n - 1n, -(2n ** 64n - 1n), 2n ** 64n, 2n ** 100n + 3n, -(2n ** 130n) - 17n, 0x123456789abcdef0123456789n];
        \\for (var x of vals) for (var y of vals) { if (y === 0n) { try { x / y; } catch (e) { out.push(e.constructor.name[0]); } continue; } out.push((x / y).toString(36), (x % y).toString(36)); }
        \\var h = 0; var str = out.join(","); for (var i = 0; i < str.length; i++) h = (h * 31 + str.charCodeAt(i)) | 0;
        \\print(out.length, h);
    ,
        \\496 -1535266236
        \\
    );
}

test "Array element appends honor subclass prototype chains, extensibility and length" {
    try helpers.expectPrintsFresh(
        \\"use strict";
        \\var out = [], log = [];
        \\class M extends Array {}
        \\var m = new M(); for (var i = 0; i < 5; i++) m[i] = i * 2; out.push(m.length, m.join());
        \\class N extends Array {}
        \\Object.defineProperty(N.prototype, "2", { set(v) { log.push(v); }, configurable: true });
        \\var n = new N(); n[0] = "a"; n[1] = "b"; n[2] = "c"; out.push(n.length, Object.keys(n).join(), log.join());
        \\var f = [1, 2]; Object.preventExtensions(f);
        \\try { f[2] = 3; out.push("no throw"); } catch (e) { out.push(e.constructor.name, f.length); }
        \\var z = [7]; Object.setPrototypeOf(z, null); z[1] = 8; out.push(z.length, Array.prototype.join.call(z));
        \\var o = Object.create(Array.prototype); var w = new M(); Object.setPrototypeOf(w, Object.create(Object.create(M.prototype))); w[0] = 1; w[1] = { k: 1 }; out.push(w.length, w[1].k);
        \\var g = []; Object.defineProperty(g, "length", { writable: false }); try { g[0] = 1; out.push("no throw"); } catch (e) { out.push(e.constructor.name, g.length); }
        \\print(out.join("|"));
    ,
        \\5|0,2,4,6,8|2|0,1|c|TypeError|2|2|7,8|2|1|TypeError|0
        \\
    );
}

test "typeof reports every value kind, functions and callable proxies included" {
    try helpers.expectPrintsFresh(
        \\var vals = [1, 1.5, "s", true, undefined, null, Symbol("q"), 10n, {}, [], function () {}, () => 1, class {}, async function () {}, function* () {}, Math.max, Math.max.bind(null), new Proxy(function () {}, {}), new Proxy({}, {}), new Map(), /x/];
        \\var out = [];
        \\for (var r = 0; r < 3; r++) for (var v of vals) { var t = typeof v; out.push(t); }
        \\print(out.slice(0, vals.length).join(), out.join() === out.slice(0, vals.length).concat(out.slice(0, vals.length), out.slice(0, vals.length)).join());
    ,
        \\number,number,string,boolean,undefined,object,symbol,bigint,object,object,function,function,function,function,function,function,function,function,object,object,object true
        \\
    );
}

test "Conditional branches convert strings, floats, symbols and BigInts with ToBoolean" {
    try helpers.expectPrintsFresh(
        \\var vals = ["", "a", "ab".slice(1), "x".repeat(40) + "y".repeat(40), 0.5, -0.0, 0 / 0, -2.5, Symbol(), 0n, 1n, -1n, 2n ** 70n, null, undefined, 0, 7, true, false, {}, []];
        \\var out = [];
        \\for (var r = 0; r < 2; r++) for (var v of vals) { var a = 0, b = 0; if (v) a = 1; if (!v) b = 1; var c = v ? 1 : 0; var d = 0; while (v) { d = 1; break; } out.push("" + a + b + c + d); }
        \\print(out.join(","));
    ,
        \\0100,1011,1011,1011,1011,0100,0100,1011,1011,0100,1011,1011,1011,0100,0100,0100,1011,1011,0100,1011,1011,0100,1011,1011,1011,1011,0100,0100,1011,1011,0100,1011,1011,1011,0100,0100,0100,1011,1011,0100,1011,1011
        \\
    );
}

test "TypedArray iteration methods read every element kind and stop at a shrunk length" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\for (var C of [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array, BigInt64Array, BigUint64Array]) {
        \\  var big = C.name.startsWith("Big");
        \\  var a = new C(5); for (var i = 0; i < 5; i++) a[i] = big ? BigInt(i * 77 - 100) : i * 77 - 100.25;
        \\  var seen = []; a.forEach(function (v, i) { seen.push(String(v)); });
        \\  out.push(C.name + ":" + seen.join("/") + ":" + String(a.find(function (v) { return v > (big ? 0n : 0); })) + ":" + a.findLastIndex(function (v) { return v < (big ? 0n : 0); }));
        \\}
        \\var rab = new ArrayBuffer(16, { maxByteLength: 16 }); var ta = new Int32Array(rab); ta.set([1, 2, 3, 4]);
        \\var got = []; ta.forEach(function (v, i) { got.push(v); if (i === 0) rab.resize(8); }); out.push(got.join("/"));
        \\print(out.join("|"));
    ,
        \\Int8Array:-100/-23/53/-126/-49:53:4|Uint8Array:156/233/53/130/207:156:-1|Uint8ClampedArray:0/0/54/131/208:54:-1|Int16Array:-100/-23/53/130/207:53:1|Uint16Array:65436/65513/53/130/207:65436:-1|Int32Array:-100/-23/53/130/207:53:1|Uint32Array:4294967196/4294967273/53/130/207:4294967196:-1|Float32Array:-100.25/-23.25/53.75/130.75/207.75:53.75:1|Float64Array:-100.25/-23.25/53.75/130.75/207.75:53.75:1|BigInt64Array:-100/-23/54/131/208:54:1|BigUint64Array:18446744073709551516/18446744073709551593/54/131/208:18446744073709551516:-1|1/2//
        \\
    );
}

test "for-in over plain objects skips symbol, hidden and deleted keys" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\var o = { a: 1, b: 2 }; o[Symbol("s")] = 3; o.c = 4; Object.defineProperty(o, "h", { value: 5, enumerable: false }); o.d = 6;
        \\var ks = []; for (var k in o) ks.push(k); out.push(ks.join());
        \\var big = {}; for (var i = 0; i < 40; i++) big["p" + i] = i; big[Symbol.iterator] = 1; delete big.p3;
        \\ks = []; for (var k in big) { ks.push(k); if (k === "p5") delete big.p6; } out.push(ks.length, ks.slice(0, 8).join());
        \\var big2 = {}; for (var i = 0; i < 40; i++) big2["q" + i] = i; ks = []; for (var k in big2) ks.push(k); out.push(ks.length, ks[39]);
        \\var p = Object.create({ inh: 1 }); p.own = 2; p[Symbol()] = 3; ks = []; for (var k in p) ks.push(k); out.push(ks.join());
        \\print(out.join("|"));
    ,
        \\a,b,c,d|38|p0,p1,p2,p4,p5,p7,p8,p9|40|q39|own,inh
        \\
    );
}

test "Integer-keyed reads on plain objects follow the prototype chain, accessors and proxies" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\var o = { 1: "a", 7: "b" }; o[100] = "c";
        \\for (var k of [0, 1, 7, 100, 101, -1, 2147483647]) out.push(String(o[k]));
        \\var base = { 3: "p" }; var d = Object.create(base); d[4] = "own"; out.push(d[3], d[4], String(d[5]));
        \\Object.defineProperty(base, 9, { get() { return "g" + this[4]; } }); out.push(d[9]);
        \\var n = Object.create(null); n[2] = "x"; out.push(n[2], String(n[3]));
        \\var arrProto = Object.create([10, 20, 30]); out.push(arrProto[1], String(arrProto[5]));
        \\o[-1] = "neg"; out.push(o[-1]);
        \\Object.prototype[42] = "op"; out.push(({})[42]); delete Object.prototype[42];
        \\var px = Object.create(new Proxy({}, { get(t, k) { return "trap" + String(k); } })); out.push(px[8]);
        \\print(out.join("|"));
    ,
        \\undefined|a|b|c|undefined|undefined|undefined|p|own|undefined|gown|x|undefined|20|undefined|neg|op|trap8
        \\
    );
}

test "Integer-keyed writes on plain objects honor setters, frozen, read-only and proxied chains" {
    try helpers.expectPrintsFresh(
        \\"use strict";
        \\var out = [];
        \\var o = {}; for (var i = 0; i < 5; i++) o[i * 2] = i; o[2] = "x"; out.push(JSON.stringify(o));
        \\var frozen = Object.freeze({ 1: "a" }); try { frozen[1] = "b"; } catch (e) { out.push(e.constructor.name); } try { frozen[2] = "b"; } catch (e) { out.push(e.constructor.name); }
        \\var ro = {}; Object.defineProperty(ro, 3, { value: 1, writable: false }); try { ro[3] = 2; } catch (e) { out.push(e.constructor.name, ro[3]); }
        \\var log = []; var base = {}; Object.defineProperty(base, 5, { set(v) { log.push(v); } }); var d = Object.create(base); d[5] = "s"; d[6] = "t"; out.push(log.join(), Object.keys(d).join());
        \\var ne = Object.preventExtensions({ 0: 1 }); ne[0] = 9; try { ne[1] = 2; } catch (e) { out.push(e.constructor.name, JSON.stringify(ne)); }
        \\var n = {}; n[-1] = "neg"; n[2147483647] = "big"; out.push(Object.keys(n).join());
        \\var px = Object.create(new Proxy({}, { set(t, k, v, r) { log.push("trap" + k); return true; } })); px[7] = 1; out.push(log.join(), String(px[7]));
        \\var ap = Object.create([]); ap[0] = "e"; out.push(ap.length, ap[0]);
        \\var held = {}; for (var i = 0; i < 3; i++) held[i] = { v: i }; out.push(held[2].v);
        \\print(out.join("|"));
    ,
        \\{"0":0,"2":"x","4":2,"6":3,"8":4}|TypeError|TypeError|TypeError|1|s|6|TypeError|{"0":9}|2147483647,-1|s,trap7|undefined|0|e|2
        \\
    );
}

test "Getters inherited several prototype links up run with the receiver" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\class A { get v() { return this._v * 2; } set w(x) { this._w = x; } get boom() { throw new Error("b" + this._v); } }
        \\class B extends A {} class C extends B { constructor() { super(); this._v = 3; } }
        \\var c = new C(); var s = 0; for (var i = 0; i < 5; i++) s += c.v; out.push(s, String(c.w));
        \\try { c.boom; } catch (e) { out.push(e.message); }
        \\var m = Object.create(Object.create(new Map([[1, 2]]))); try { m.size; } catch (e) { out.push(e.constructor.name); }
        \\var bound = { get x() { return this.y; } }; var b2 = Object.create(Object.create(bound)); b2.y = "own"; out.push(b2.x);
        \\Object.defineProperty(A.prototype, "v", { get() { return "redefined"; } }); out.push(c.v);
        \\print(out.join("|"));
    ,
        \\30|undefined|b3|TypeError|own|redefined
        \\
    );
}

test "Accessor stores run one-parameter setters and leave the assigned value" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\function run() {
        \\  var v = 0, log = [];
        \\  var o = {}; Object.defineProperty(o, "x", { get() { return v; }, set(n) { v = n * 2; } });
        \\  for (var i = 0; i < 5; i++) { o.x = i; log.push(o.x); }
        \\  var r = (o.x = 7); log.push(r, v);
        \\  class P { set val(q) { this._q = q + 1; return 99; } get val() { return this._q; } }
        \\  var p = new P(); for (var i = 0; i < 3; i++) p.val = i; log.push(p.val);
        \\  var thrower = { set t(z) { if (z > 1) throw new Error("set" + z); this.k = z; } };
        \\  try { for (var i = 0; i < 4; i++) thrower.t = i; } catch (e) { log.push(e.message, thrower.k); }
        \\  var sloppy = { set s(a) { this.got = a; } }; for (var i = 0; i < 3; i++) sloppy.s = { i }; log.push(sloppy.got.i);
        \\  var two = { set w(a) { this.wa = a; } }; two.w = 5; log.push(two.wa);
        \\  return log.join();
        \\}
        \\for (var k = 0; k < 2; k++) out.push(run());
        \\var top = { set z(q) { this.zz = q; } }; top.z = 4; out.push(top.zz);
        \\print(out.join("|"));
    ,
        \\0,2,4,6,8,7,14,3,set2,1,2,5|0,2,4,6,8,7,14,3,set2,1,2,5|4
        \\
    );
}

test "for-in over arrays yields present index strings, then named and inherited keys" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\var a = [1, 2, 3, 4]; a.extra = "e"; var ks = []; for (var k in a) ks.push(k + ":" + typeof k); out.push(ks.join());
        \\var b = [1, , 3]; ks = []; for (var k in b) ks.push(k); out.push(ks.join());
        \\var c = [0, 1, 2, 3, 4]; ks = []; for (var k in c) { ks.push(k); if (k === "1") c.length = 3; } out.push(ks.join());
        \\var d = [5, 6]; ks = []; for (var k in d) { ks.push(k); if (k === "0") delete d[1]; } out.push(ks.join());
        \\Array.prototype.inh = 1; var e = [9]; ks = []; for (var k in e) ks.push(k); delete Array.prototype.inh; out.push(ks.join());
        \\var big = []; for (var i = 0; i < 3000; i++) big.push(i); var s = 0; for (var k in big) s += +k; out.push(s);
        \\print(out.join("|"));
    ,
        \\0:string,1:string,2:string,3:string,extra:string|0,2|0,1,2|0|0,inh|4498500
        \\
    );
}

test "Derived constructor returns and typeof-function tests keep their results" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\class A { constructor(x) { this.x = x; } }
        \\class B extends A { constructor(x) { super(x); return this; } }
        \\class C extends A { constructor(x) { super(x); return { other: x }; } }
        \\class D extends A { constructor(x) { super(x); return undefined; } }
        \\class E extends A { constructor(x) { super(x); return 5; } }
        \\class F extends A { constructor(x) { super(x); } }
        \\for (var i = 0; i < 3; i++) out.push(new B(i).x, JSON.stringify(new C(i)), new D(i).x, new F(i).x);
        \\try { new E(1); } catch (e) { out.push(e.constructor.name); }
        \\var vals = [function () {}, class {}, Math.max, {}, [], 1, "s", null, undefined, Symbol(), 1n, new Proxy(function () {}, {}), new Proxy({}, {}), /r/];
        \\out.push(vals.map(function (v) { return typeof v === "function"; }).join());
        \\print(out.join("|"));
    ,
        \\0|{"other":0}|0|0|1|{"other":1}|1|1|2|{"other":2}|2|2|TypeError|true,true,true,false,false,false,false,false,false,false,false,true,false,false
        \\
    );
}

test "Absent keys on primitives and internal-slot objects read undefined through their chains" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\var vals = [5, 1.5, true, false, "str", 10n, Symbol("q"), "x".repeat(3)];
        \\for (var v of vals) out.push(String(v.klass), String(v.length), typeof v.toString, String(v["123"]), String(v[4294967294]));
        \\Number.prototype.klass = "N"; out.push((7).klass); delete Number.prototype.klass;
        \\Object.defineProperty(Object.prototype, "ghost", { get() { return typeof this; }, configurable: true }); out.push((3).ghost, "s".ghost, true.ghost); delete Object.prototype.ghost;
        \\var s = new Set([1]), m = new Map(); out.push(String(s.__v_raw), String(m.nope), s.size, typeof s.has);
        \\Set.prototype.extra = 1; out.push(s.extra); delete Set.prototype.extra;
        \\print(out.join("|"));
    ,
        \\undefined|undefined|function|undefined|undefined|undefined|undefined|function|undefined|undefined|undefined|undefined|function|undefined|undefined|undefined|undefined|function|undefined|undefined|undefined|3|function|undefined|undefined|undefined|undefined|function|undefined|undefined|undefined|undefined|function|undefined|undefined|undefined|3|function|undefined|undefined|N|object|object|object|undefined|undefined|1|function|1
        \\
    );
}

test "String index reads return one-character strings, undefined past the end and inherited index keys" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\var s = "héllo", w = "a中b", r = "x".repeat(30) + "yz";
        \\for (var i = -1; i < 7; i++) out.push(String(s[i]), String(w[i]));
        \\out.push(r[30], r[31], String(r[32]), "abc"[1.5], "abc"["1"]);
        \\String.prototype[9] = "proto"; out.push("ab"[9]); delete String.prototype[9];
        \\print(out.join("|"));
    ,
        \\undefined|undefined|h|a|é|中|l|b|l|undefined|o|undefined|undefined|undefined|undefined|undefined|y|z|undefined||b|proto
        \\
    );
}

test "Local += mixes int32 and float64 operands with the generic add's result" {
    try helpers.expectPrintsFresh(
        \\function f() {
        \\  var out = [];
        \\  var a = 0.5; for (var i = 0; i < 4; i++) a += i; out.push(a);
        \\  var b = 3; b += 0.25; b += -3.25; out.push(Object.is(b, 0), 1 / b);
        \\  var c = -0; c += 0; out.push(Object.is(c, 0));
        \\  var d = -0.0; var z = 0; d += z; out.push(Object.is(d, 0));
        \\  var e = 2147483647.5; e += 1; out.push(e);
        \\  var g = NaN; g += 1; out.push(g);
        \\  var h = 1; h += Infinity; out.push(h);
        \\  var t = 0; for (var k = 0; k < 100000; k++) t += k * 70000; out.push(t);
        \\  var s = "x"; s += 1; out.push(s);
        \\  var n = 1.5; n += 2; out.push(n, typeof n);
        \\  return out.join("|");
        \\}
        \\print(f());
    ,
        \\6.5|true|Infinity|true|true|2147483648.5|NaN|Infinity|349996500000000|x1|3.5|number
        \\
    );
}

test "for-of over generators honours a replaced or own next method" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\function* g() { yield 1; yield 2; }
        \\var s = 0; for (var x of g()) s += x; out.push(s);
        \\var GP = Object.getPrototypeOf(g.prototype); var orig = GP.next;
        \\GP.next = function () { var r = orig.call(this); if (!r.done) r.value *= 10; return r; };
        \\s = 0; for (var x of g()) s += x; out.push(s);
        \\GP.next = orig;
        \\var it = g(); it.next = function () { return { done: true }; }; s = 0; for (var x of it) s += x; out.push(s);
        \\s = 0; for (var x of g()) s += x; out.push(s);
        \\print(out.join("|"));
    ,
        \\3|30|0|3
        \\
    );
}

test "Array for-of and destructuring over a virtual iterator record keep the protocol's observable steps" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\const log=(...a)=>out.push(a.map(x=>typeof x==='object'&&x!==null?JSON.stringify(x):String(x)).join(' '));
        \\// basic
        \\{ const [a,b,c]=[1,2]; log(a,b,c); }
        \\{ let a,b; [a,b]=[b,1]; [a,b]=[b,a]; log(a,b); }
        \\{ const [h,...t]=[1,2,3]; log(h,t); }
        \\{ const [,x,,y=9]=[1,2,3]; log(x,y); }
        \\// holes read through the prototype
        \\{ Array.prototype[1]='proto'; const r=[0,,2]; const [a,b,c]=r; log(a,b,c); delete Array.prototype[1]; }
        \\// getter on an index
        \\{ const r=[1,2,3]; Object.defineProperty(r,1,{get(){log('get1'); return 'g'}}); const [a,b,c]=r; log(a,b,c); }
        \\// mutation while iterating
        \\{ const r=[1,2,3]; const seen=[]; for(const x of r){ seen.push(x); if(x===1) r.push(4); if(x===2) r.length=3; } log(seen); }
        \\{ const r=[1,2,3]; const seen=[]; for(const x of r){ seen.push(x); if(x===1){ r.length=0; } } log(seen); r.push(7); log(r); }
        \\// exhausted iterator stays exhausted: after done, growth is not seen
        \\{ const r=[1]; let n=0; const [a,b]=(r); r.push(5); log(a,b); }
        \\// default initializer mutates the source
        \\{ const r=[undefined,2]; const [a=(r[1]='changed',1),b]=r; log(a,b); }
        \\// assignment targets evaluated in order with element reads
        \\{ const r=[1,2]; const o={}; [o[(log('k0'),'x')], o[(log('k1'),'y')]] = r; log(o); }
        \\// return() added to the iterator prototype chain mid-destructure
        \\{
        \\  const AIP=Object.getPrototypeOf([][Symbol.iterator]());
        \\  const r=[1,2,3];
        \\  AIP.return=function(){ log('return called', Object.prototype.toString.call(this)); return {}; };
        \\  const [a]=r; log(a);
        \\  for(const x of r){ log('loop',x); break; }
        \\  try { for(const x of r){ throw new Error('boom'); } } catch(e){ log('caught',e.message); }
        \\  const [p,q,s,t]=r; log(p,q,s,t); // exhausted: no return
        \\  delete AIP.return;
        \\}
        \\// return on Object.prototype
        \\{
        \\  Object.prototype.return=function(){ log('O.p.return', this[Symbol.toStringTag]); return {}; };
        \\  const [a]=[1,2]; log(a);
        \\  delete Object.prototype.return;
        \\}
        \\// return that returns a non-object must throw on normal close
        \\{
        \\  const AIP=Object.getPrototypeOf([][Symbol.iterator]());
        \\  AIP.return=function(){ return 1; };
        \\  try { const [a]=[1,2]; log('no throw'); } catch(e){ log(e.constructor.name); }
        \\  delete AIP.return;
        \\}
        \\// next replaced after start: the captured next still runs
        \\{
        \\  const AIP=Object.getPrototypeOf([][Symbol.iterator]());
        \\  const orig=AIP.next; const seen=[];
        \\  for(const x of [1,2,3]){ seen.push(x); AIP.next=function(){ return {done:true}; }; }
        \\  log(seen); 
        \\  const [z]=[5]; log(z);
        \\  AIP.next=orig;
        \\  const [w]=[6]; log(w);
        \\}
        \\// Symbol.iterator replaced
        \\{
        \\  const orig=Array.prototype[Symbol.iterator];
        \\  Array.prototype[Symbol.iterator]=function*(){ yield 'custom'; };
        \\  const [a]=[1]; log(a);
        \\  Array.prototype[Symbol.iterator]=orig;
        \\  const r=[1,2]; r[Symbol.iterator]=function*(){ yield 'own'; }; const [b]=r; log(b);
        \\}
        \\// yield* over an array, and a generator suspended inside for-of over an array
        \\{
        \\  function* g(){ yield* [1,2,3]; }
        \\  log([...g()]);
        \\  function* h(){ for(const x of [1,2,3]) yield x*2; }
        \\  const it=h(); log(it.next().value); log(it.next().value); log(JSON.stringify(it.return(9))); log(JSON.stringify(it.next()));
        \\  function* k(){ try { for(const x of [1,2,3]) yield x; } finally { log('fin'); } }
        \\  const it2=k(); it2.next(); it2.return(1);
        \\  const it3=k(); it3.next(); try{ it3.throw(new Error('t')); }catch(e){ log('thrown',e.message); }
        \\}
        \\// nested, labeled break/continue, return from inside
        \\{
        \\  function f(){ for(const [a,b] of [[1,2],[3,4]]){ for(const x of [a,b]){ if(x===3) return x; } } }
        \\  log(f());
        \\  let s=0; outer: for(const x of [1,2,3]){ for(const y of [1,2,3]){ if(y===2) continue outer; if(x===3) break outer; s+=x*y; } } log(s);
        \\}
        \\// subclass, frozen, sparse, array-likes, typed arrays, arguments
        \\{
        \\  class M extends Array{}; const m=M.from([1,2]); const [a,b]=m; log(a,b);
        \\  const fr=Object.freeze([1,2]); const [c,d]=fr; log(c,d);
        \\  const sp=[]; sp[5]=1; const [e,,,,,f]=sp; log(e,f);
        \\  const [g,h]=new Uint8Array([7,8]); log(g,h);
        \\  (function(){ const [i,j]=arguments; log(i,j); })(1,2);
        \\  const [k,l]='ab'; log(k,l);
        \\  const big=[]; big.length=3; const seen=[]; for(const x of big) seen.push(x); log(seen.length, seen[0]);
        \\}
        \\// try/finally inside for-of with catch above record
        \\{
        \\  const r=[1,2,3]; const seen=[];
        \\  for(const x of r){ try { if(x===2) throw 1; seen.push(x); } catch(e){ seen.push('c'); } finally { seen.push('f'); } }
        \\  log(seen);
        \\}
        \\print(out.join("\n"));
    ,
        \\1 2 undefined
        \\1 undefined
        \\1 [2,3]
        \\2 9
        \\0 proto 2
        \\get1
        \\1 g 3
        \\[1,2,3]
        \\[1]
        \\[7]
        \\1 undefined
        \\1 changed
        \\k0
        \\k1
        \\{"x":1,"y":2}
        \\return called [object Array Iterator]
        \\1
        \\loop 1
        \\return called [object Array Iterator]
        \\return called [object Array Iterator]
        \\caught boom
        \\1 2 3 undefined
        \\O.p.return Array Iterator
        \\1
        \\TypeError
        \\[1,2,3]
        \\undefined
        \\6
        \\custom
        \\own
        \\[1,2,3]
        \\2
        \\4
        \\{"value":9,"done":true}
        \\{"done":true}
        \\fin
        \\fin
        \\thrown t
        \\3
        \\3
        \\1 2
        \\1 2
        \\undefined 1
        \\7 8
        \\1 2
        \\a b
        \\3 undefined
        \\[1,"f","c","f",3,"f"]
        \\
    );
}

test "An iterator whose next is an int32 fails its first step with a TypeError" {
    try helpers.expectPrintsFresh(
        \\function t(f) { try { f(); return "no throw"; } catch (e) { return e.constructor.name; } }
        \\var mk = function (n) { var o = {}; o[Symbol.iterator] = function () { return { next: n }; }; return o; };
        \\var out = [];
        \\out.push(t(function () { for (var x of mk(5)) {} }));
        \\out.push(t(function () { var [a] = mk(0); }));
        \\out.push(t(function () { function* g() { yield* mk(7); } Array.from(g()); }));
        \\out.push(t(function () { var arr = [10, 20]; arr.next = 1; var src = {}; src[Symbol.iterator] = function () { return arr; }; var [a, b] = src; }));
        \\out.push(t(async function () { for await (var x of mk(3)) {} }));
        \\print(out.join("|"));
    ,
        \\TypeError|TypeError|TypeError|TypeError|no throw
        \\
    );
}

test "Objects with three or four inline property slots grow, shrink and survive collections like any other" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\function P3(a, b, c) { this.a = a; this.b = b; this.c = c; }
        \\function P4(a, b, c, d) { this.a = a; this.b = b; this.c = c; this.d = d; }
        \\function P5(a) { this.a = a; this.b = 1; this.c = 2; this.d = 3; this.e = 4; }
        \\for (var i = 0; i < 40; i++) {
        \\  var o3 = { x: i, y: 1, z: 2 }, o4 = { p: i, q: "s", r: [i], s: { n: i } }, o5 = { a: 1, b: 2, c: 3, d: 4, e: i };
        \\  o3.w = 7; o3.v = 8; delete o3.y; o4.t = o3; o4.u = 1; o4.v = 2; o4.w = 3; o4.x = 4;
        \\  var a = new P3(i, 2, 3), b = new P4(i, 2, 3, 4), c = new P5(i);
        \\  a.d = 1; a.e = 2; b.e = 5; b.f = 6; delete b.a; b.g = 7; Object.freeze(a);
        \\  var wm = new WeakMap(); wm.set(o4, i); Object.defineProperty(o4, "acc", { get: function () { return this.p; } });
        \\  if (i === 39) out.push(JSON.stringify([o3, o4.acc, Object.keys(o4).join(""), o5, a, b, c, wm.get(o4)]));
        \\}
        \\out.push(JSON.stringify({ a: 1, b: 2, a: 3, c: 4 }), JSON.stringify({ a: 1, b: 2, c: 3, ...{ z: 9 } }), JSON.stringify({ a: 1, b: 2, ["c"]: 3, d: 4 }));
        \\out.push(JSON.stringify({ a: 1, b: 2, c: 3, get d() { return 4; } }), Object.keys({ a: 1, b: 2, c: 3, m() {} }).join(""), JSON.stringify({ __proto__: null, a: 1, b: 2, c: 3 }));
        \\var keep = []; for (var i = 0; i < 60000; i++) { var o = { x: i, y: i + 1, z: [i], w: null }; if (i % 1000 === 0) keep.push(o); }
        \\out.push(keep.length, keep[57].z[0], keep[59].y);
        \\var big = []; for (var i = 0; i < 20000; i++) big.push(new P3(i, { k: i }, "s" + i)); out.push(big[19999].b.k, big[123].c);
        \\print(out.join("\n"));
    ,
        \\[{"x":39,"z":2,"w":7,"v":8},39,"pqrstuvwx",{"a":1,"b":2,"c":3,"d":4,"e":39},{"a":39,"b":2,"c":3,"d":1,"e":2},{"b":2,"c":3,"d":4,"e":5,"f":6,"g":7},{"a":39,"b":1,"c":2,"d":3,"e":4},39]
        \\{"a":3,"b":2,"c":4}
        \\{"a":1,"b":2,"c":3,"z":9}
        \\{"a":1,"b":2,"c":3,"d":4}
        \\{"a":1,"b":2,"c":3,"d":4}
        \\abcm
        \\{"a":1,"b":2,"c":3}
        \\60
        \\57000
        \\59001
        \\19999
        \\s123
        \\
    );
}

test "Object spread and Object.assign into an empty object copy the source layout without sharing its fate" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\const src={a:1,b:"x",c:[1],d:{n:1}};
        \\for(let i=0;i<30;i++){
        \\  const s1={...src}; const s2={...src,e:i}; const s3={z:0,...src}; const s4=Object.assign({},src); const s5=Object.assign({},src,{q:i});
        \\  s1.a=i; s1.f=1; delete s1.b; s2.c.push(i);
        \\  if(i===29) out.push(j(s1),j(s2),j(s3),j(s4),j(s5),j(src),Object.keys(s1).join(""));
        \\}
        \\// source mutated after being spread: the copies keep their layout
        \\{ const a={p:1,q:2}; const b={...a}; a.r=3; delete a.p; a.q=9; const c={...a}; out.push(j(a),j(b),j(c)); b.r=7; out.push(j(a),j(b)); }
        \\// frozen, accessor, non-enumerable, symbol, index, proto-different sources take the generic path
        \\{ const f=Object.freeze({a:1,b:2}); const g={...f}; g.a=5; out.push(j(g), Object.isFrozen(g)); }
        \\{ const o={a:1,get b(){return 2}}; out.push(j({...o})); }
        \\{ const o={a:1}; Object.defineProperty(o,"h",{value:1,enumerable:false}); out.push(j({...o}), Object.getOwnPropertyNames({...o}).join()); }
        \\{ const sy=Symbol("s"); const o={a:1,[sy]:2}; const c={...o}; out.push(j(c), c[sy]); }
        \\{ const o={2:"two",a:1,1:"one"}; out.push(j({...o}), Object.keys({...o}).join()); }
        \\{ class K{ constructor(){ this.x=1; this.y=2; } m(){} } const k=new K(); const c={...k}; out.push(j(c), c instanceof K, Object.getPrototypeOf(c)===Object.prototype); }
        \\{ const n=Object.create(null); n.a=1; n.b=2; const c={...n}; out.push(j(c), Object.getPrototypeOf(c)===Object.prototype); const d=Object.assign(Object.create(null),n); out.push(j(d), Object.getPrototypeOf(d)); }
        \\// rest
        \\{ const {a,...rest}=src; out.push(a, j(rest)); }
        \\// assign onto a non-empty or setter-bearing target
        \\{ const t={a:0}; Object.assign(t,src); out.push(j(t)); let hit=0; const u={set a(v){hit=v}}; Object.assign(u,src); out.push(hit, j(Object.keys(u))); }
        \\// shared layout stays independent
        \\{ const a={x:1,y:2,z:3}; const b={...a}; const c={...b}; b.x=10; c.y=20; delete c.z; c.w=1; out.push(j(a),j(b),j(c)); }
        \\// many copies across collections
        \\{ const keep=[]; for(let i=0;i<30000;i++){ const o={...src,i}; if(i%5000===0) keep.push(o); } out.push(keep.length, keep[5].i, keep[3].d.n); }
        \\print(out.join("\n"));
    ,
        \\{"a":29,"c":[1,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29],"d":{"n":1},"f":1}
        \\{"a":1,"b":"x","c":[1,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29],"d":{"n":1},"e":29}
        \\{"z":0,"a":1,"b":"x","c":[1,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29],"d":{"n":1}}
        \\{"a":1,"b":"x","c":[1,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29],"d":{"n":1}}
        \\{"a":1,"b":"x","c":[1,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29],"d":{"n":1},"q":29}
        \\{"a":1,"b":"x","c":[1,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29],"d":{"n":1}}
        \\acdf
        \\{"q":9,"r":3}
        \\{"p":1,"q":2}
        \\{"q":9,"r":3}
        \\{"q":9,"r":3}
        \\{"p":1,"q":2,"r":7}
        \\{"a":5,"b":2}
        \\false
        \\{"a":1,"b":2}
        \\{"a":1}
        \\a
        \\{"a":1}
        \\2
        \\{"1":"one","2":"two","a":1}
        \\1,2,a
        \\{"x":1,"y":2}
        \\false
        \\true
        \\{"a":1,"b":2}
        \\true
        \\{"a":1,"b":2}
        \\
        \\1
        \\{"b":"x","c":[1,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29],"d":{"n":1}}
        \\{"a":1,"b":"x","c":[1,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29],"d":{"n":1}}
        \\1
        \\["a","b","c","d"]
        \\{"x":1,"y":2,"z":3}
        \\{"x":10,"y":2,"z":3}
        \\{"x":1,"y":20,"w":1}
        \\6
        \\25000
        \\1
        \\
    );
}

test "Object.keys, values and entries order index keys first and skip symbols, hidden and inherited keys" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify; const sy=Symbol("s");
        \\const objs=[ {a:1,b:2,c:3,d:4}, {b:1,2:"x",a:2,1:"y"}, {a:1,[sy]:2,b:3}, {a:1,"4294967294":2,"4294967295":3,"2147483648":4,b:5}, {}, {"01":1,"1":2,"-1":3,"1.5":4},
        \\  Object.create({inherited:1},{own:{value:1,enumerable:true},hid:{value:2,enumerable:false}}), [7,8,9], Object.assign([1,2],{x:1}), "str", new Map([[1,2]]), function f(a){}, {get g(){return 1}, a:2},
        \\  Object.freeze({z:1,y:2}), (()=>{ const o={a:1,b:2,c:3}; delete o.b; o.d=4; return o })(), (()=>{ const o={}; for(let i=0;i<40;i++) o["k"+i]=i; return o })() ];
        \\for(const o of objs) out.push(j(Object.keys(o)), j(Object.values(o)), j(Object.entries(o)));
        \\class P{ #p=1; x=1; y=2; static s=3 } out.push(j(Object.keys(new P())), j(Object.keys(P)));
        \\print(out.join("\n"));
    ,
        \\["a","b","c","d"]
        \\[1,2,3,4]
        \\[["a",1],["b",2],["c",3],["d",4]]
        \\["1","2","b","a"]
        \\["y","x",1,2]
        \\[["1","y"],["2","x"],["b",1],["a",2]]
        \\["a","b"]
        \\[1,3]
        \\[["a",1],["b",3]]
        \\["2147483648","4294967294","a","4294967295","b"]
        \\[4,2,1,3,5]
        \\[["2147483648",4],["4294967294",2],["a",1],["4294967295",3],["b",5]]
        \\[]
        \\[]
        \\[]
        \\["1","01","-1","1.5"]
        \\[2,1,3,4]
        \\[["1",2],["01",1],["-1",3],["1.5",4]]
        \\["own"]
        \\[1]
        \\[["own",1]]
        \\["0","1","2"]
        \\[7,8,9]
        \\[["0",7],["1",8],["2",9]]
        \\["0","1","x"]
        \\[1,2,1]
        \\[["0",1],["1",2],["x",1]]
        \\["0","1","2"]
        \\["s","t","r"]
        \\[["0","s"],["1","t"],["2","r"]]
        \\[]
        \\[]
        \\[]
        \\[]
        \\[]
        \\[]
        \\["g","a"]
        \\[1,2]
        \\[["g",1],["a",2]]
        \\["z","y"]
        \\[1,2]
        \\[["z",1],["y",2]]
        \\["a","c","d"]
        \\[1,3,4]
        \\[["a",1],["c",3],["d",4]]
        \\["k0","k1","k2","k3","k4","k5","k6","k7","k8","k9","k10","k11","k12","k13","k14","k15","k16","k17","k18","k19","k20","k21","k22","k23","k24","k25","k26","k27","k28","k29","k30","k31","k32","k33","k34","k35","k36","k37","k38","k39"]
        \\[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39]
        \\[["k0",0],["k1",1],["k2",2],["k3",3],["k4",4],["k5",5],["k6",6],["k7",7],["k8",8],["k9",9],["k10",10],["k11",11],["k12",12],["k13",13],["k14",14],["k15",15],["k16",16],["k17",17],["k18",18],["k19",19],["k20",20],["k21",21],["k22",22],["k23",23],["k24",24],["k25",25],["k26",26],["k27",27],["k28",28],["k29",29],["k30",30],["k31",31],["k32",32],["k33",33],["k34",34],["k35",35],["k36",36],["k37",37],["k38",38],["k39",39]]
        \\["x","y"]
        \\["s"]
        \\
    );
}

test "A call whose argument list is one spread passes the iterated values and leaves the source alone" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\function f(...r){ return r.length+":"+r.join() }
        \\function g(a,b,c){ return [a,b,c,arguments.length].join() }
        \\const o={m(...r){ return this===o ? r.join("|") : "bad" }};
        \\class C{ constructor(...r){ this.r=r } } class D extends C{ constructor(...r){ super(...r) } }
        \\const a=[1,2,3];
        \\out.push(f(...a), g(...a), o.m(...a), j(new C(...a).r), j(new D(...a).r), f(...a,4), f(0,...a), f(...a,...a), f(...[]), Math.max(...a), g(...[1]));
        \\// the callee mutates its arguments / the source array: the source is unaffected and read once
        \\function mut(x,y){ arguments[0]=99; x=5; a.push(7); return x+y }
        \\out.push(mut(...a), j(a)); a.length=3;
        \\function rest(...r){ r.push("z"); r[0]="changed"; return r.length } out.push(rest(...a), j(a));
        \\// holes, getters, subclass, array-likes, strings, sets, generators, typed arrays
        \\const holey=[1,,3]; out.push(g(...holey));
        \\Array.prototype[1]="P"; out.push(g(...holey)); delete Array.prototype[1];
        \\const gt=[1,2,3]; Object.defineProperty(gt,1,{get(){ out.push("getter"); return "G" }}); out.push(g(...gt));
        \\class M extends Array{} out.push(g(...M.from([4,5,6])));
        \\out.push(g(..."xyz"), g(...new Set([7,8,9])), g(...(function*(){ yield 1; yield 2 })()), g(...new Uint8Array([1,2,3])));
        \\// patched iteration protocol
        \\{ const orig=Array.prototype[Symbol.iterator]; Array.prototype[Symbol.iterator]=function*(){ yield "custom" }; out.push(f(...a)); Array.prototype[Symbol.iterator]=orig; }
        \\{ const AIP=Object.getPrototypeOf([][Symbol.iterator]()); const orig=AIP.next; let n=0; AIP.next=function(){ n++; return orig.call(this) }; out.push(f(...a), n); AIP.next=orig; }
        \\{ const b=[1,2]; b[Symbol.iterator]=function*(){ yield "own" }; out.push(f(...b)); }
        \\// errors
        \\for(const bad of [null, undefined, 5, {}]){ try{ f(...bad); out.push("no throw") }catch(e){ out.push(e.constructor.name) } }
        \\// evaluation order
        \\{ const log=[]; const h=()=>{ log.push("callee"); return f }; const arr=()=>{ log.push("args"); return a }; h()(...arr()); out.push(log.join()); }
        \\// eval, optional call, tagged, apply/bind forwarding, big arrays
        \\out.push(eval(...["1+1"]), o.m?.(...a), f?.(...a));
        \\{ const big=[]; for(let i=0;i<5000;i++) big.push(i); out.push(f(...big).length, Math.max(...big)); }
        \\{ let s=0; for(let i=0;i<20000;i++){ s+=g(...a).length } out.push(s) }
        \\print(out.join("\n"));
    ,
        \\3:1,2,3
        \\1,2,3,3
        \\1|2|3
        \\[1,2,3]
        \\[1,2,3]
        \\4:1,2,3,4
        \\4:0,1,2,3
        \\6:1,2,3,1,2,3
        \\0:
        \\3
        \\1,,,1
        \\7
        \\[1,2,3,7]
        \\4
        \\[1,2,3]
        \\1,,3,3
        \\1,P,3,3
        \\getter
        \\1,G,3,3
        \\4,5,6,3
        \\x,y,z,3
        \\7,8,9,3
        \\1,2,,2
        \\1,2,3,3
        \\1:custom
        \\3:1,2,3
        \\4
        \\1:own
        \\TypeError
        \\TypeError
        \\TypeError
        \\TypeError
        \\callee,args
        \\2
        \\1|2|3
        \\3:1,2,3
        \\23894
        \\4999
        \\140000
        \\
    );
}

test "A property add cached at its put_field site still sees setters, read-only slots and prototype changes" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\function P(x,y){ this.x=x; this.y=y; this.z=x+y; }
        \\class C{ constructor(a){ this.a=a; this.b=a*2; } }
        \\class D extends C{ constructor(a){ super(a); this.c=3; } }
        \\function mk(o,v){ o.v=v; return o; }
        \\let hit=[];
        \\for(let i=0;i<60;i++){
        \\  const p=new P(i,1); let c="threw", d="threw"; try{ c=new C(i); d=new D(i) }catch(e){ hit.push(e.constructor.name) }
        \\  if(i===20){ Object.defineProperty(P.prototype,"y",{set(v){ hit.push("Py"+v) }, configurable:true}); }
        \\  if(i===25){ delete P.prototype.y; }
        \\  if(i===30){ Object.defineProperty(Object.prototype,"z",{set(v){ hit.push("Oz") }, configurable:true}); }
        \\  if(i===32){ delete Object.prototype.z; }
        \\  if(i===35){ Object.defineProperty(C.prototype,"b",{value:"ro",writable:false,configurable:true}); }
        \\  if(i===37){ delete C.prototype.b; }
        \\  if(i===40){ Object.setPrototypeOf(P.prototype,{ set x(v){ hit.push("chain x") } }); }
        \\  if(i===42){ Object.setPrototypeOf(P.prototype,Object.prototype); }
        \\  if(i===45){ C.prototype.a="shadowed data"; }
        \\  if(i%5===0||i===21||i===31||i===36||i===41||i===46) out.push(i+":"+j(p)+j(c)+j(d)+Object.keys(p).join(""));
        \\}
        \\out.push(hit.length, hit.slice(0,6).join());
        \\// non-extensible, frozen, sealed receivers; strict mode throws
        \\{ "use strict"; }
        \\for(let i=0;i<12;i++){ const o={}; if(i===6) Object.preventExtensions(o); if(i===8) Object.freeze(o); mk(o,i); if(i>=5) out.push(j(o)); }
        \\(function(){ "use strict"; const r=[]; for(let i=0;i<8;i++){ const o={}; if(i===5) Object.preventExtensions(o); try{ o.q=i; r.push(o.q) }catch(e){ r.push(e.constructor.name) } } out.push(r.join()); })();
        \\// receivers of different kinds at one site
        \\{ const r=[]; for(const o of [{}, {}, [], function(){}, Object.create(null), new Map(), {v:1}, Object.create({v:5}), Object.create({set v(x){ r.push("set"+x) }}), new Proxy({}, {set(t,k,v){ r.push("trap"); t[k]=v; return true }}), {} ]){ mk(o,7); r.push(o.v) } out.push(r.join()); }
        \\// with environment, global, arguments
        \\{ const r=[]; function f(){ for(let i=0;i<5;i++){ arguments.k=i } return arguments.k } r.push(f()); var g1; for(let i=0;i<5;i++){ globalThis.gq=i } r.push(gq); out.push(r.join()); }
        \\// many instances survive collections with the right layout
        \\{ const keep=[]; for(let i=0;i<30000;i++){ const p=new P(i,{n:i}); if(i%1500===0) keep.push(p) } out.push(keep.length, keep[7].x, keep[19].y.n, typeof keep[3].z); }
        \\print(out.join("\n"));
    ,
        \\0:{"x":0,"y":1,"z":1}{"a":0,"b":0}{"a":0,"b":0,"c":3}xyz
        \\5:{"x":5,"y":1,"z":6}{"a":5,"b":10}{"a":5,"b":10,"c":3}xyz
        \\10:{"x":10,"y":1,"z":11}{"a":10,"b":20}{"a":10,"b":20,"c":3}xyz
        \\15:{"x":15,"y":1,"z":16}{"a":15,"b":30}{"a":15,"b":30,"c":3}xyz
        \\20:{"x":20,"y":1,"z":21}{"a":20,"b":40}{"a":20,"b":40,"c":3}xyz
        \\21:{"x":21,"z":22}{"a":21,"b":42}{"a":21,"b":42,"c":3}xz
        \\25:{"x":25,"z":26}{"a":25,"b":50}{"a":25,"b":50,"c":3}xz
        \\30:{"x":30,"y":1,"z":31}{"a":30,"b":60}{"a":30,"b":60,"c":3}xyz
        \\31:{"x":31,"y":1}{"a":31,"b":62}{"a":31,"b":62,"c":3}xy
        \\35:{"x":35,"y":1,"z":36}{"a":35,"b":70}{"a":35,"b":70,"c":3}xyz
        \\36:{"x":36,"y":1,"z":37}"threw""threw"xyz
        \\40:{"x":40,"y":1,"z":41}{"a":40,"b":80}{"a":40,"b":80,"c":3}xyz
        \\41:{"y":1,"z":42}{"a":41,"b":82}{"a":41,"b":82,"c":3}yz
        \\45:{"x":45,"y":1,"z":46}{"a":45,"b":90}{"a":45,"b":90,"c":3}xyz
        \\46:{"x":46,"y":1,"z":47}{"a":46,"b":92}{"a":46,"b":92,"c":3}xyz
        \\50:{"x":50,"y":1,"z":51}{"a":50,"b":100}{"a":50,"b":100,"c":3}xyz
        \\55:{"x":55,"y":1,"z":56}{"a":55,"b":110}{"a":55,"b":110,"c":3}xyz
        \\11
        \\Py1,Py1,Py1,Py1,Py1,Oz
        \\{"v":5}
        \\{}
        \\{"v":7}
        \\{}
        \\{"v":9}
        \\{"v":10}
        \\{"v":11}
        \\0,1,2,3,4,TypeError,6,7
        \\7,7,7,7,7,7,7,7,set7,,trap,7,7
        \\4,4
        \\20
        \\10500
        \\28500
        \\string
        \\
    );
}

test "sort of a reversed or already sorted array is exact and stable, and ASCII case mapping matches every width" {
    try helpers.expectPrintsFresh(
        \\var out = [];
        \\var asc = []; for (var i = 0; i < 40; i++) asc.push(i);
        \\var calls = 0;
        \\var desc = asc.slice().sort(function (a, b) { calls++; return b - a; });
        \\out.push(desc.join(""), calls);
        \\calls = 0; asc.slice().sort(function (a, b) { calls++; return a - b; }); out.push(calls);
        \\var recs = []; for (var i = 0; i < 30; i++) recs.push({ k: 29 - i, tag: "t" + i });
        \\out.push(recs.slice().sort(function (a, b) { return a.k - b.k; }).map(function (r) { return r.tag; }).join(""));
        \\var ties = []; for (var i = 0; i < 24; i++) ties.push({ k: i < 12 ? 2 : 1, i: i });
        \\out.push(ties.sort(function (a, b) { return a.k - b.k; }).map(function (r) { return r.i; }).join(","));
        \\var same = []; for (var i = 0; i < 20; i++) same.push({ i: i });
        \\out.push(same.sort(function () { return 0; }).map(function (r) { return r.i; }).join(","));
        \\out.push([20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1].sort().join(","));
        \\var t = []; try { asc.slice().sort(function (a, b) { if (a === 20) throw new Error("stop"); return b - a; }); } catch (e) { t.push(e.message); } out.push(t.join());
        \\var ok = true;
        \\for (var n = 0; n < 70; n++) {
        \\  var s = ""; for (var i = 0; i < n; i++) s += String.fromCharCode(32 + ((i * 7 + n) % 95));
        \\  var u = s.toUpperCase(), l = s.toLowerCase();
        \\  for (var i = 0; i < n; i++) { var c = s.charCodeAt(i); if (u.charCodeAt(i) !== (c >= 97 && c <= 122 ? c - 32 : c) || l.charCodeAt(i) !== (c >= 65 && c <= 90 ? c + 32 : c)) ok = false; }
        \\}
        \\out.push(ok, ("a".repeat(40) + "\u00e9").toUpperCase().length, "stra\u00dfe".toUpperCase());
        \\var text = "the quick brown fox jumps over the lazy dog ".repeat(3);
        \\out.push(text.replaceAll("the", "a").length, text.replace("lazy", "x").indexOf("x"), text.split(" ").length, text.split("the").join("-").length, "aaa".replaceAll("aa", "b"), "abab".split("ab").length, "x".replaceAll("xyz", "q"));
        \\print(out.join("\n"));
    ,
        \\3938373635343332313029282726252423222120191817161514131211109876543210
        \\39
        \\39
        \\t29t28t27t26t25t24t23t22t21t20t19t18t17t16t15t14t13t12t11t10t9t8t7t6t5t4t3t2t1t0
        \\12,13,14,15,16,17,18,19,20,21,22,23,0,1,2,3,4,5,6,7,8,9,10,11
        \\0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19
        \\1,10,11,12,13,14,15,16,17,18,19,2,20,3,4,5,6,7,8,9
        \\stop
        \\true
        \\41
        \\STRASSE
        \\120
        \\18
        \\28
        \\120
        \\ba
        \\3
        \\x
        \\
    );
}

test "JSON.stringify escapes exactly the characters JSON requires in keys and values of every width" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\const strs=['', 'plain', 'a"b', 'back\\slash', 'tab\there', 'nl\nx', 'ctl\u0001\u001f', 'é latin1 ÿ', 'wide 中文', 'emoji 😀', 'lone \ud800 x', 'lone2 \udc00', 'x'.repeat(15)+'"', 'x'.repeat(16)+'\\', 'x'.repeat(17)+'\n'+'y'.repeat(20), 'x'.repeat(31)+'é', '  ', 'a'.repeat(100)];
        \\for(const s of strs){ out.push(JSON.stringify(s)); out.push(JSON.stringify({[s]:s, k:[s]})); }
        \\out.push(JSON.stringify({a:1,b:'x',c:[1,2,{d:null}],e:true,f:undefined,g(){},[Symbol('s')]:1, 2:'two', 1:'one', "key with \"quote\"":1, 'ключ':2}));
        \\out.push(JSON.stringify({a:1,b:[1,2]},null,2), JSON.stringify('x',null,'\t'), JSON.stringify({toJSON(){ return 'tj' }}), JSON.stringify(new Date(0)), JSON.stringify([NaN,Infinity,-0,1e21,0.1]), JSON.stringify(Object.create({inh:1},{own:{value:2,enumerable:true}})));
        \\print(out.join('\n'));
    ,
        \\""
        \\{"":"","k":[""]}
        \\"plain"
        \\{"plain":"plain","k":["plain"]}
        \\"a\"b"
        \\{"a\"b":"a\"b","k":["a\"b"]}
        \\"back\\slash"
        \\{"back\\slash":"back\\slash","k":["back\\slash"]}
        \\"tab\there"
        \\{"tab\there":"tab\there","k":["tab\there"]}
        \\"nl\nx"
        \\{"nl\nx":"nl\nx","k":["nl\nx"]}
        \\"ctl\u0001\u001f"
        \\{"ctl\u0001\u001f":"ctl\u0001\u001f","k":["ctl\u0001\u001f"]}
        \\"é latin1 ÿ"
        \\{"é latin1 ÿ":"é latin1 ÿ","k":["é latin1 ÿ"]}
        \\"wide 中文"
        \\{"wide 中文":"wide 中文","k":["wide 中文"]}
        \\"emoji 😀"
        \\{"emoji 😀":"emoji 😀","k":["emoji 😀"]}
        \\"lone \ud800 x"
        \\{"lone \ud800 x":"lone \ud800 x","k":["lone \ud800 x"]}
        \\"lone2 \udc00"
        \\{"lone2 \udc00":"lone2 \udc00","k":["lone2 \udc00"]}
        \\"xxxxxxxxxxxxxxx\""
        \\{"xxxxxxxxxxxxxxx\"":"xxxxxxxxxxxxxxx\"","k":["xxxxxxxxxxxxxxx\""]}
        \\"xxxxxxxxxxxxxxxx\\"
        \\{"xxxxxxxxxxxxxxxx\\":"xxxxxxxxxxxxxxxx\\","k":["xxxxxxxxxxxxxxxx\\"]}
        \\"xxxxxxxxxxxxxxxxx\nyyyyyyyyyyyyyyyyyyyy"
        \\{"xxxxxxxxxxxxxxxxx\nyyyyyyyyyyyyyyyyyyyy":"xxxxxxxxxxxxxxxxx\nyyyyyyyyyyyyyyyyyyyy","k":["xxxxxxxxxxxxxxxxx\nyyyyyyyyyyyyyyyyyyyy"]}
        \\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxé"
        \\{"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxé":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxé","k":["xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxé"]}
        \\"  "
        \\{"  ":"  ","k":["  "]}
        \\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        \\{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","k":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]}
        \\{"1":"one","2":"two","a":1,"b":"x","c":[1,2,{"d":null}],"e":true,"key with \"quote\"":1,"ключ":2}
        \\{
        \\  "a": 1,
        \\  "b": [
        \\    1,
        \\    2
        \\  ]
        \\}
        \\"x"
        \\"tj"
        \\"1970-01-01T00:00:00.000Z"
        \\[null,null,0,1e+21,0.1]
        \\{"own":2}
        \\
    );
}

test "JSON.parse of repeated records keeps key order, duplicate keys and odd keys exact" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\const texts=['{"a":1,"b":2}', '[{"id":1,"name":"x"},{"id":2,"name":"y"},{"name":"z","id":3},{"id":4,"name":"w","extra":true}]', '{"a":1,"a":2,"b":3,"a":4}', '{"0":"zero","b":1,"1":"one","a":2}', '{"__proto__":{"x":1},"k":2}', '{"":1," ":2,"\\u0061":3,"a":4}', '{"é":1,"中":2,"k\\"q":3}', '[[],{},[{}],{"a":[]}]', '{"a":{"b":{"c":{"d":[1,2,{"e":null}]}}}}', '{"length":1,"constructor":2,"toString":3,"valueOf":4,"hasOwnProperty":5}', '{"a":1,"b":2,"c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9}', '  { "sp" : [ 1 , 2 ] , "t" : true , "f" : false , "n" : null , "num" : -1.5e3 }  '];
        \\for(const t of texts){ const v=JSON.parse(t); out.push(j(v), Object.keys(v).join('|'), typeof v); }
        \\const recs=[]; for(let i=0;i<300;i++) recs.push({id:i,name:'n'+i,tags:['a','b'],nested:{k:i},flag:i%2===0});
        \\const back=JSON.parse(j(recs)); out.push(back.length, j(back[0]), j(back[299]), Object.keys(back[150]).join(), back[7].nested.k, back[8].flag);
        \\back[0].extra=1; out.push(j(back[0]), j(back[1]));
        \\const p=JSON.parse('{"__proto__":5,"a":1}'); out.push(Object.getPrototypeOf(p)===Object.prototype, j(Object.getOwnPropertyNames(p)));
        \\for(const bad of ['{"a":}', '{a:1}', '[1,]', '{"a":1,}', '"unterminated', '{"a":1 "b":2}']){ try{ JSON.parse(bad); out.push('no throw') }catch(e){ out.push(e.constructor.name) } }
        \\out.push(j(JSON.parse('{"a":1,"b":{"c":2}}',(k,v)=>typeof v==='number'?v*2:v)));
        \\print(out.join('\n'));
    ,
        \\{"a":1,"b":2}
        \\a|b
        \\object
        \\[{"id":1,"name":"x"},{"id":2,"name":"y"},{"name":"z","id":3},{"id":4,"name":"w","extra":true}]
        \\0|1|2|3
        \\object
        \\{"a":4,"b":3}
        \\a|b
        \\object
        \\{"0":"zero","1":"one","b":1,"a":2}
        \\0|1|b|a
        \\object
        \\{"__proto__":{"x":1},"k":2}
        \\__proto__|k
        \\object
        \\{"":1," ":2,"a":4}
        \\| |a
        \\object
        \\{"é":1,"中":2,"k\"q":3}
        \\é|中|k"q
        \\object
        \\[[],{},[{}],{"a":[]}]
        \\0|1|2|3
        \\object
        \\{"a":{"b":{"c":{"d":[1,2,{"e":null}]}}}}
        \\a
        \\object
        \\{"length":1,"constructor":2,"toString":3,"valueOf":4,"hasOwnProperty":5}
        \\length|constructor|toString|valueOf|hasOwnProperty
        \\object
        \\{"a":1,"b":2,"c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9}
        \\a|b|c|d|e|f|g|h|i
        \\object
        \\{"sp":[1,2],"t":true,"f":false,"n":null,"num":-1500}
        \\sp|t|f|n|num
        \\object
        \\300
        \\{"id":0,"name":"n0","tags":["a","b"],"nested":{"k":0},"flag":true}
        \\{"id":299,"name":"n299","tags":["a","b"],"nested":{"k":299},"flag":false}
        \\id,name,tags,nested,flag
        \\7
        \\true
        \\{"id":0,"name":"n0","tags":["a","b"],"nested":{"k":0},"flag":true,"extra":1}
        \\{"id":1,"name":"n1","tags":["a","b"],"nested":{"k":1},"flag":false}
        \\true
        \\["__proto__","a"]
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\{"a":2,"b":{"c":4}}
        \\
    );
}

test "Short array literals grow, shrink, sort and survive collections from their inline element slots" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\for(let i=0;i<40;i++){
        \\  const a1=[i], a2=[i,'s'], a3=[i,{k:i},[i]], a4=[1,2,3,4], a5=[1,2,3,4,5];
        \\  a1.push(1,2,3,4,5); a2.length=1; a2.push('x'); a3.unshift(0); a3.pop(); a3.splice(1,1,'a','b','c'); a4.reverse(); a4.length=6; a4[5]=9; a5.shift();
        \\  const b=[i,i+1,i+2]; b[7]=1; const c=[1,2]; delete c[0]; const d=[3,1,2]; d.sort(); const e=[1,2,3,4].concat([5],[6,7]); const f=[..."ab", ...[i]]; const g=[1,2,3].map(x=>x*2).filter(x=>x>2);
        \\  const h=[1,2]; h.foo='bar'; h.length=0; h.push(7,8,9,10,11,12);
        \\  const k=[i,[i,[i,[i]]]]; const m=Object.freeze([1,2]); const n=[1,2,3]; n.fill(0); n.copyWithin(0,1);
        \\  if(i===39) out.push(j([a1,a2,a3,a4,a5,b,c,d,e,f,g,h,h.foo,k,m,n]), b.length, 0 in c, Object.keys(h).join());
        \\}
        \\const keep=[]; for(let i=0;i<40000;i++){ const p=[i,{v:i},'s'+(i&7),i*0.5]; if(i%2000===0) keep.push(p); if(i%2500===0){ p.push(1,2,3,4,5,6,7,8,9); keep.push(p) } }
        \\out.push(keep.length, j(keep[3]), keep[keep.length-1].length, keep[5][1].v);
        \\const pairs=new Map([[1,'a'],[2,'b']]); out.push(j([...pairs]), j(Object.entries({x:1,y:2})), j(Array.from('ab',(c,i)=>[c,i])));
        \\function sw(){ let a=1,b=2; for(let i=0;i<1000;i++){ [a,b]=[b,a+b&1023] } return a+b } out.push(sw());
        \\const [p,q,...r]=[1,2,3,4,5]; out.push(p,q,j(r), j(Array.of(1,2,3)), j(new Array(3).fill(1)), j([1,2,3].slice(1)), j([[1,2],[3,4]].flat()), j(Array.from([1,2,3])));
        \\print(out.join('\n'));
    ,
        \\[[39,1,2,3,4,5],[39,"x"],[0,"a","b","c",{"k":39}],[4,3,2,1,null,9],[2,3,4,5],[39,40,41,null,null,null,null,1],[null,2],[1,2,3],[1,2,3,4,5,6,7],["a","b",39],[4,6],[7,8,9,10,11,12],"bar",[39,[39,[39,[39]]]],[1,2],[0,0,0]]
        \\8
        \\false
        \\0,1,2,3,4,5,foo
        \\36
        \\[2500,{"v":2500},"s4",1250,1,2,3,4,5,6,7,8,9]
        \\4
        \\5000
        \\[[1,"a"],[2,"b"]]
        \\[["x",1],["y",2]]
        \\[["a",0],["b",1]]
        \\861
        \\1
        \\2
        \\[3,4,5]
        \\[1,2,3]
        \\[1,1,1]
        \\[2,3]
        \\[1,2,3,4]
        \\[1,2,3]
        \\
    );
}

test "JSON.parse builds arrays of every length, short ones in one piece" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\const texts=['[]','[1]','[1,2]','[1,2,3]','[1,2,3,4]','[1,2,3,4,5]','[1,2,3,4,5,6,7,8,9,10,11]','[[1,2],[3,4],[5,[6,[7,[8,[9]]]]]]','[{"a":[1,2]},{"a":[]},{"a":[1,2,3,4,5]}]','[ 1 , "two" , null , true , {"k":[false]} ]','["a","b","c","d","e","f"]','[1.5,-2e3,0,-0]','[[],[[]],[[],[]]]'];
        \\for(const t of texts){ const v=JSON.parse(t); out.push(j(v)+' '+v.length+' '+Array.isArray(v)); v.push('x'); v.length=Math.max(0,v.length-2); v.unshift(0); out.push(j(v)); }
        \\const big=JSON.parse('['+Array.from({length:3000},(_, i)=>'['+i+','+(i+1)+']').join(',')+']'); out.push(big.length, j(big[2999]), big[1500][1]);
        \\const pts=[]; for(let i=0;i<20000;i++){ const p=JSON.parse('{"p":['+i+',2,3],"q":[1,2,3,4,5,6]}'); if(i%2000===0) pts.push(p) } out.push(j(pts[9]), pts.length);
        \\for(const bad of ['[1,2','[1,,2]','[1 2]','[,]','[1,2,3,4,5,]','[1,2,3,4,]']){ try{ JSON.parse(bad); out.push('no throw') }catch(e){ out.push(e.constructor.name) } }
        \\print(out.join('\n'));
    ,
        \\[] 0 true
        \\[0]
        \\[1] 1 true
        \\[0]
        \\[1,2] 2 true
        \\[0,1]
        \\[1,2,3] 3 true
        \\[0,1,2]
        \\[1,2,3,4] 4 true
        \\[0,1,2,3]
        \\[1,2,3,4,5] 5 true
        \\[0,1,2,3,4]
        \\[1,2,3,4,5,6,7,8,9,10,11] 11 true
        \\[0,1,2,3,4,5,6,7,8,9,10]
        \\[[1,2],[3,4],[5,[6,[7,[8,[9]]]]]] 3 true
        \\[0,[1,2],[3,4]]
        \\[{"a":[1,2]},{"a":[]},{"a":[1,2,3,4,5]}] 3 true
        \\[0,{"a":[1,2]},{"a":[]}]
        \\[1,"two",null,true,{"k":[false]}] 5 true
        \\[0,1,"two",null,true]
        \\["a","b","c","d","e","f"] 6 true
        \\[0,"a","b","c","d","e"]
        \\[1.5,-2000,0,0] 4 true
        \\[0,1.5,-2000,0]
        \\[[],[[]],[[],[]]] 3 true
        \\[0,[],[[]]]
        \\3000
        \\[2999,3000]
        \\1501
        \\{"p":[18000,2,3],"q":[1,2,3,4,5,6]}
        \\10
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\
    );
}

test "Entry pairs, slices and the default-species check behave the same with inline element storage" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\const m=new Map([[1,'a'],[{k:1},[2]],['s',null]]); const st=new Set([1,'x',{o:1}]);
        \\for(const e of m){ e.push('extra'); out.push(j(e), e.length) } for(const [k,v] of m) out.push(j([k,v]));
        \\out.push(j([...m.entries()]), j([...st.entries()]), j(Object.entries({a:1,b:[2],c:{d:3}})), j([...[5,6,7].entries()]), j(Array.from(m)), j(Array.from(st.entries(), e=>e.reverse())));
        \\const big=[1,2,3,4,5,6,7,8]; out.push(j(big.slice(0,0)), j(big.slice(1,2)), j(big.slice(2,6)), j(big.slice(1,6)), j(big.slice(-3)), j(big.slice()), j([1,2].slice(0,5)));
        \\const sl=big.slice(2,4); sl.push(9,9,9,9); sl.length=1; sl.unshift(0); out.push(j(sl));
        \\class MyA extends Array{} const ma=MyA.from([1,2,3]); const s2=ma.slice(0,2); out.push(s2 instanceof MyA, j(s2), s2.length);
        \\{ const saved=globalThis.Array; globalThis.Array=function Fake(){}; const r=[1,2,3].slice(1); const q=[1,2,3].map(x=>x*2); out.push(j(r), r.constructor===saved, j(q), Object.getPrototypeOf(q)===saved.prototype); globalThis.Array=saved; }
        \\{ const a=[1,2,3]; a.constructor={[Symbol.species]: function(n){ return {length:0, made:'species'} }}; const r=a.slice(1); out.push(r.made, j(Object.keys(r))); }
        \\{ const orig=Array.prototype.constructor; Array.prototype.constructor=undefined; out.push(j([1,2].slice(1)), Array.isArray([1,2].map(x=>x))); Array.prototype.constructor=orig; }
        \\const keep=[]; for(let i=0;i<30000;i++){ const e=Object.entries({k:i})[0]; const s=big.slice(i&3,(i&3)+3); if(i%3000===0){ keep.push(e,s) } } out.push(j(keep.slice(-2)), keep.length);
        \\print(out.join('\n'));
    ,
        \\[1,"a","extra"]
        \\3
        \\[{"k":1},[2],"extra"]
        \\3
        \\["s",null,"extra"]
        \\3
        \\[1,"a"]
        \\[{"k":1},[2]]
        \\["s",null]
        \\[[1,"a"],[{"k":1},[2]],["s",null]]
        \\[[1,1],["x","x"],[{"o":1},{"o":1}]]
        \\[["a",1],["b",[2]],["c",{"d":3}]]
        \\[[0,5],[1,6],[2,7]]
        \\[[1,"a"],[{"k":1},[2]],["s",null]]
        \\[[1,1],["x","x"],[{"o":1},{"o":1}]]
        \\[]
        \\[2]
        \\[3,4,5,6]
        \\[2,3,4,5,6]
        \\[6,7,8]
        \\[1,2,3,4,5,6,7,8]
        \\[1,2]
        \\[0,3]
        \\true
        \\[1,2]
        \\2
        \\[2,3]
        \\true
        \\[2,4,6]
        \\true
        \\species
        \\["0","1","length","made"]
        \\[2]
        \\true
        \\[["k",27000],[1,2,3]]
        \\20
        \\
    );
}

test "Property adds in derived-class constructors still see setters, read-only slots and chain changes on any link" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify; let hit=[];
        \\class A{ constructor(a){ this.a=a } }
        \\class B extends A{ constructor(a){ super(a); this.b=a+1 } }
        \\class C extends B{ constructor(a){ super(a); this.c=a+2 } }
        \\class D extends C{ constructor(a){ super(a); this.d=a+3 } }
        \\for(let i=0;i<80;i++){
        \\  let b='threw',c='threw',d='threw';
        \\  try{ b=new B(i); c=new C(i); d=new D(i) }catch(e){ hit.push(e.constructor.name+i) }
        \\  if(i===20) Object.defineProperty(A.prototype,'b',{set(v){ hit.push('A.b='+v) },configurable:true});
        \\  if(i===24) delete A.prototype.b;
        \\  if(i===30) Object.defineProperty(Object.prototype,'c',{set(v){ hit.push('O.c') },configurable:true});
        \\  if(i===33) delete Object.prototype.c;
        \\  if(i===40) Object.defineProperty(B.prototype,'a',{value:0,writable:false,configurable:true});
        \\  if(i===43) delete B.prototype.a;
        \\  if(i===50) Object.setPrototypeOf(A.prototype,{ set d(v){ hit.push('root d') } });
        \\  if(i===53) Object.setPrototypeOf(A.prototype,Object.prototype);
        \\  if(i===60) Object.freeze(C.prototype);
        \\  if(i%10===1||i===22||i===31||i===41||i===51||i===61) out.push(i+':'+j(b)+j(c)+j(d));
        \\}
        \\out.push(hit.length, hit.slice(0,8).join());
        \\const keep=[]; for(let i=0;i<20000;i++){ const c=new C(i); if(i%1300===0) keep.push(c) } out.push(j(keep[7]), keep.length, keep[14] instanceof A);
        \\print(out.join('\n'));
    ,
        \\1:{"a":1,"b":2}{"a":1,"b":2,"c":3}{"a":1,"b":2,"c":3,"d":4}
        \\11:{"a":11,"b":12}{"a":11,"b":12,"c":13}{"a":11,"b":12,"c":13,"d":14}
        \\21:{"a":21}{"a":21,"c":23}{"a":21,"c":23,"d":24}
        \\22:{"a":22}{"a":22,"c":24}{"a":22,"c":24,"d":25}
        \\31:{"a":31,"b":32}{"a":31,"b":32}{"a":31,"b":32,"d":34}
        \\41:"threw""threw""threw"
        \\51:{"a":51,"b":52}{"a":51,"b":52,"c":53}{"a":51,"b":52,"c":53}
        \\61:{"a":61,"b":62}{"a":61,"b":62,"c":63}{"a":61,"b":62,"c":63,"d":64}
        \\71:{"a":71,"b":72}{"a":71,"b":72,"c":73}{"a":71,"b":72,"c":73,"d":74}
        \\24
        \\A.b=22,A.b=22,A.b=22,A.b=23,A.b=23,A.b=23,A.b=24,A.b=24
        \\{"a":9100,"b":9101,"c":9102}
        \\16
        \\true
        \\
    );
}

test "Array spread copies the iterated values whether or not the iteration protocol is pristine" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\const a=[1,2,3], h=[1,,3], big=[]; for(let i=0;i<50;i++) big.push(i);
        \\out.push(j([...a]), j([...a,4]), j([0,...a]), j([...a,...a]), j([...h]), j([...big].length), j([...[]]), j([..."ab"]), j([...new Set([1,2])]), j([...a.keys()]));
        \\Array.prototype[1]='P'; out.push(j([...h])); delete Array.prototype[1];
        \\{ const g=[1,2,3]; Object.defineProperty(g,1,{get(){ out.push('get'); return 'G' }}); out.push(j([...g])); }
        \\{ const orig=Array.prototype[Symbol.iterator]; Array.prototype[Symbol.iterator]=function*(){ yield 'c' }; out.push(j([...a])); Array.prototype[Symbol.iterator]=orig; }
        \\{ const AIP=Object.getPrototypeOf([][Symbol.iterator]()); const orig=AIP.next; let n=0; AIP.next=function(){ n++; return orig.call(this) }; out.push(j([...a]), n); AIP.next=orig; }
        \\{ const o=[1,2]; o[Symbol.iterator]=function*(){ yield 'own' }; out.push(j([...o])); class M extends Array{} out.push(j([...M.from([7,8])])); }
        \\for(const bad of [null,undefined,5,{}]){ try{ [...bad]; out.push('no throw') }catch(e){ out.push(e.constructor.name) } }
        \\{ const t=[1,2]; const r=[...t,...t,...t,...t,...t]; r.push(9); out.push(j(r), j(t)); const z=[...a]; z[0]=99; z.length=1; out.push(j(z), j(a)); }
        \\const keep=[]; for(let i=0;i<20000;i++){ const c=[...a,i,{k:i}]; if(i%2000===0) keep.push(c) } out.push(j(keep[9]), keep.length);
        \\print(out.join('\n'));
    ,
        \\[1,2,3]
        \\[1,2,3,4]
        \\[0,1,2,3]
        \\[1,2,3,1,2,3]
        \\[1,null,3]
        \\50
        \\[]
        \\["a","b"]
        \\[1,2]
        \\[0,1,2]
        \\[1,"P",3]
        \\get
        \\[1,"G",3]
        \\["c"]
        \\[1,2,3]
        \\4
        \\["own"]
        \\[7,8]
        \\TypeError
        \\TypeError
        \\TypeError
        \\TypeError
        \\[1,2,1,2,1,2,1,2,1,2,9]
        \\[1,2]
        \\[99]
        \\[1,2,3]
        \\[1,2,3,18000,{"k":18000}]
        \\10
        \\
    );
}

test "A literal key that repeats or overrides a spread one replaces the value and nothing else" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify; const base={a:1,b:2,c:3};
        \\for(let i=0;i<30;i++){ const o={...base,b:i,z:1}; const p={a:1,a:i,a:{k:i}}; const q={...base,...{c:9},a:'x',a:'y'}; if(i===29) out.push(j(o),j(p),j(q),Object.keys(o).join(''),j(base)); }
        \\{ const fr=Object.freeze({a:1}); const o={...fr,a:2}; o.a=3; out.push(j(o)); }
        \\{ const acc={get a(){ return 1 }}; const o={...acc,a:5}; out.push(j(o), Object.getOwnPropertyDescriptor(o,'a').writable); }
        \\{ const o={a:1,get a(){ return 2 }}; out.push(o.a, typeof Object.getOwnPropertyDescriptor(o,'a').get); const r={get a(){ return 2 },a:3}; out.push(r.a, Object.getOwnPropertyDescriptor(r,'a').writable); }
        \\{ const k=[]; for(let i=0;i<20000;i++){ const o={...base,b:{n:i}}; if(i%2000===0) k.push(o) } out.push(j(k[9]), k.length); }
        \\{ class F{ x=1; x=2; y=this.x } out.push(j(new F())); }
        \\print(out.join('\n'));
    ,
        \\{"a":1,"b":29,"c":3,"z":1}
        \\{"a":{"k":29}}
        \\{"a":"y","b":2,"c":9}
        \\abcz
        \\{"a":1,"b":2,"c":3}
        \\{"a":3}
        \\{"a":5}
        \\true
        \\2
        \\function
        \\3
        \\true
        \\{"a":1,"b":{"n":18000},"c":3}
        \\10
        \\{"x":2,"y":2}
        \\
    );
}

test "Spreading or Array.from over a Set or Map copies every live entry in order" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\const st=new Set(); for(let i=0;i<100;i++) st.add(i%7===0?{o:i}:i); st.delete(5); st.delete(50); st.add('tail');
        \\const m=new Map(); for(let i=0;i<70;i++) m.set('k'+i,[i]); m.delete('k3'); m.set('k1','re');
        \\out.push(j([...st]).length, [...st].length, j(Array.from(st).slice(-3)), j([...m.keys()].slice(0,5)), j([...m.values()].slice(0,3)), j([...m].slice(0,2)), Array.from(m.keys()).length, j([0,...st].slice(0,3)), j([...new Set([3,1,3,2,1])]), j([...new Set()]), j(Array.from(new Set('hello'))));
        \\{ const it=st.values(); it.next(); it.next(); const rest=[...it]; out.push(rest.length, j(rest.slice(0,2)), j(it.next())); }
        \\{ const big=new Set(); for(let i=0;i<1000;i++) big.add(i); const a=[...big]; out.push(a.length, a[999], a[31], a[32], a[33]); const b=Array.from(big, x=>x*2); out.push(b[500]); }
        \\{ const keep=[]; for(let i=0;i<3000;i++){ const s=new Set([i,{v:i},'s'+i, i+1, i+2]); const a=[...s]; if(i%300===0) keep.push(a) } out.push(j(keep[9]), keep.length); }
        \\print(out.join('\n'));
    ,
        \\383
        \\99
        \\[{"o":98},99,"tail"]
        \\["k0","k1","k2","k4","k5"]
        \\[[0],"re",[2]]
        \\[["k0",[0]],["k1","re"]]
        \\69
        \\[0,{"o":0},1]
        \\[3,1,2]
        \\[]
        \\["h","e","l","o"]
        \\97
        \\[2,3]
        \\{"done":true}
        \\1000
        \\999
        \\31
        \\32
        \\33
        \\1000
        \\[2700,{"v":2700},"s2700",2701,2702]
        \\10
        \\
    );
}

test "for-of over a Set or Map sees entries added, deleted and cleared while it runs, and a replaced next" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const j=JSON.stringify;
        \\const st=new Set([1,2,3,4,5]); const m=new Map([['a',1],['b',2],['c',3]]);
        \\{ const seen=[]; for(const x of st){ seen.push(x); if(x===2){ st.delete(3); st.add(9) } if(x===9) st.add(10) } out.push(j(seen), j([...st])); }
        \\{ const seen=[]; for(const k of m.keys()){ seen.push(k); if(k==='a'){ m.delete('b'); m.set('z',26) } } out.push(j(seen)); const vs=[]; for(const v of m.values()) vs.push(v); out.push(j(vs)); }
        \\{ const seen=[]; for(const x of st){ seen.push(x); if(seen.length===2) st.clear(); } out.push(j(seen), st.size); st.add(7); st.add(8); }
        \\{ const seen=[]; for(const x of st){ seen.push(x); if(x===7) break } for(const x of st) seen.push(x); out.push(j(seen)); }
        \\{ const it=st.values(); const seen=[]; for(const x of it){ seen.push(x); break } for(const x of it) seen.push(x); out.push(j(seen), j(it.next())); }
        \\{ const SIP=Object.getPrototypeOf(new Set()[Symbol.iterator]()); const orig=SIP.next; let n=0; const seen=[]; for(const x of new Set([1,2,3])){ seen.push(x); if(x===1) SIP.next=function(){ n++; return orig.call(this) } } out.push(j(seen), n); SIP.next=function(){ n++; return orig.call(this) }; for(const x of new Set([4,5])) seen.push(x); out.push(j(seen), n); SIP.next=orig; }
        \\{ const big=new Set(); for(let i=0;i<300;i++) big.add(i); for(let i=0;i<300;i+=2) big.delete(i); let s=0,c=0; for(const x of big){ s+=x; c++; if(c===10) for(let k=1;k<100;k+=2) big.delete(k) } out.push(s,c,big.size); }
        \\{ function* g(){ for(const x of new Set(['p','q'])) yield x } out.push(j([...g()])); const o={}; let t=0; for(const [k,v] of new Map([[o,1],[2,o]])) t+=typeof k==='object'?1:2; out.push(t); }
        \\{ let total=0; const keep=[]; for(let r=0;r<2000;r++){ const s=new Set([r,{v:r},'x'+r]); for(const x of s){ total+=typeof x==='number'?1:0; if(r%500===0 && typeof x==='object') keep.push(x) } } out.push(total, j(keep)); }
        \\print(out.join('\n'));
    ,
        \\[1,2,4,5,9,10]
        \\[1,2,4,5,9,10]
        \\["a","c","z"]
        \\[1,3,26]
        \\[1,2]
        \\0
        \\[7,7,8]
        \\[7,8]
        \\{"done":true}
        \\[1,2,3]
        \\0
        \\[1,2,3,4,5]
        \\3
        \\20100
        \\110
        \\100
        \\["p","q"]
        \\3
        \\2000
        \\[{"v":0},{"v":500},{"v":1000},{"v":1500}]
        \\
    );
}

test "TypedArray length reads stay exact through own properties, prototype changes, a replaced getter, resizing and detaching" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\const TA=Object.getPrototypeOf(Uint8Array);
        \\function len(t){ let n=0; for(let i=0;i<5;i++) n=t.length; return n }
        \\const u8=new Uint8Array(7), f64=new Float64Array(3), i16=new Int16Array(new ArrayBuffer(16),4,2);
        \\out.push(len(u8),len(f64),len(i16),len(new Uint8Array(0)),len(new BigInt64Array(2)));
        \\{ const t=new Uint8Array(4); t.extra=1; out.push(len(t)); Object.defineProperty(t,'length',{value:99}); out.push(len(t)); }
        \\{ const t=new Uint8Array(4); Object.setPrototypeOf(t,{length:'proto'}); out.push(len(t)); const s=new Uint8Array(5); Object.setPrototypeOf(s,Array.prototype); out.push(len(s)); }
        \\{ class My extends Uint8Array{} const m=new My(6); out.push(len(m)); class My2 extends Uint8Array{ get length(){ return -1 } } out.push(len(new My2(3))); }
        \\{ Object.defineProperty(Uint16Array.prototype,'length',{get(){ return 'shadow' },configurable:true}); out.push(len(new Uint16Array(2)), len(u8)); delete Uint16Array.prototype.length; out.push(len(new Uint16Array(2))); }
        \\{ const d=Object.getOwnPropertyDescriptor(TA.prototype,'length'); let calls=0; Object.defineProperty(TA.prototype,'length',{get(){ calls++; return d.get.call(this)+100 },configurable:true}); out.push(len(u8), calls>0); Object.defineProperty(TA.prototype,'length',d); out.push(len(u8)); }
        \\{ const buf=new ArrayBuffer(8,{maxByteLength:32}); const t=new Uint8Array(buf); out.push(len(t)); buf.resize(20); out.push(len(t)); buf.resize(4); out.push(len(t)); const fixed=new Uint8Array(buf,0,4); buf.resize(2); out.push(len(fixed)); }
        \\{ const ab=new ArrayBuffer(8); const t=new Uint8Array(ab); out.push(len(t)); ab.transfer(); out.push(len(t)); }
        \\{ const o=Object.create(u8); let r; try{ r=o.length }catch(e){ r=e.constructor.name } out.push(r); }
        \\{ let s=0; const big=new Float32Array(1000); for(let i=0;i<big.length;i++) s+=1; out.push(s); }
        \\print(out.join('|'));
    ,
        \\7|3|2|0|2|4|99|proto|0|6|-1|shadow|7|2|107|true|7|8|20|4|0|8|0|TypeError|1000
        \\
    );
}

test "a native algorithm keeps one fence across its callbacks: throws, nested and interleaved sites, recursion, stacks and collections" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\function names(e){ return String(e.stack).split('\n').map(l=>(/at ([\w$ ]+)/.exec(l)||[])[1]).filter(n=>n&&!/eval|anonymous|Object|Array|Function|Module|node|run|exec|wrapSafe|load|require/.test(n)).join('>') }
        \\try { [1,2,3].forEach(function cb(x){ if(x===2) throw new Error('mid') }) } catch(e){ out.push(names(e)) }
        \\try { Array.prototype.forEach.call({length:3,0:1,get 1(){ throw new Error('getter') },2:3}, function cb(){}) } catch(e){ out.push(e.message) }
        \\[1,2].forEach(function outer(a){ [3,4].map(function inner(b){ if(a===2&&b===4) out.push(names(new Error('deep'))); return b }) });
        \\function* g(){ yield 1; yield 2; yield 3 }
        \\out.push(Array.from(g(), function m(x){ return x*2 }).join());
        \\{ const it={ i:0, [Symbol.iterator](){ return this }, next(){ return this.i<3?{value:this.i++,done:false}:{done:true} } }; out.push(Array.from(it, x=>x+1).join()); }
        \\try { let n=0; Array.from({[Symbol.iterator](){ return { next(){ if(n++===1) throw new Error('next2'); return {value:1,done:false} } } }}, function m(x){ return x }) } catch(e){ out.push(e.message) }
        \\try { [3,1,2].sort(function cmp(a,b){ if(a===1||b===1) throw new RangeError('cmp'); return a-b }) } catch(e){ out.push(names(e)) }
        \\function depth(n){ return n===0?0:[n].map(x=>depth(x-1)+1)[0] } out.push(depth(150));
        \\function inf(){ return [1].map(inf) } try { inf() } catch(e){ out.push(typeof e) }
        \\out.push(depth(10));
        \\out.push([1,2,3].map(function(x){ return this.k+x+arguments.length }, {k:10}).join());
        \\out.push([1,2,3,4].reduce((a,b)=>a+b,0),[1,2,3].find(x=>x>1),[1,2].some(x=>x>5),[1,2].every(x=>x>0),[1,2,3].filter(x=>x&1).join(),[1,2].flatMap(x=>[x,x]).join(),[1,2,3].findLast(x=>x<3));
        \\let s=0; { const m=new Map([[1,2],[3,4]]); m.forEach((v,k)=>{ s+=v*k }); new Set([5,6]).forEach(v=>{ s+=v }); }
        \\out.push(s,'a-b-c'.replace(/-/g,(x,i)=>i),JSON.stringify({a:1,b:[2,3]},function(k,v){ return typeof v==='number'?v+1:v }),JSON.stringify(JSON.parse('{"a":1,"b":[2,3]}',function(k,v){ return typeof v==='number'?v*2:v })));
        \\{ const arr=[1,2,3]; arr.forEach((x,i)=>{ if(i===0) arr.forEach(y=>{ s+=y }) }); out.push(s); }
        \\out.push([1,2].map(function*(x){ yield x }).map(g=>g.next().value).join());
        \\[1,2,3].forEach(function cb3(x){ if(x===3) out.push(names(new Error('third'))) });
        \\{ const o={length:2,get 0(){ out.push(names(new Error('g0'))); return 1 },1:2}; Array.prototype.forEach.call(o,function cb4(x){ if(x===2) out.push(names(new Error('cb'))) }); }
        \\out.push([1,2].map(x=>{ try { [x].forEach(()=>{ throw x }) } catch(e){ return e*10 } finally { s++ } }).join());
        \\out.push([1,4].map(Math.sqrt.bind(null)).join(),['1','2'].map(Number).join(),[1,2].map(new Proxy(x=>x*3,{})).join());
        \\out.push(new Int8Array([1,2,3]).map(x=>x*2).join(),Array.from('abc',c=>c.toUpperCase()).join(''),'abc'.replaceAll('b',()=>'X'));
        \\{ const big=[]; [1,2,3,4,5,6,7,8].forEach(x=>{ for(let i=0;i<5000;i++) big.push({x,i}); }); out.push(big.length, big[39999].x); }
        \\{ let t=0; const r=[1,2,3].map(x=>{ try { return [x,x].reduce((a,b)=>{ if(x===2) throw new Error('r'); return a+b }) } catch(e){ t++; return -1 } }); out.push(r.join(), t); }
        \\{ const seen=[]; try { [1,2,3].forEach(x=>{ seen.push(x); if(x===2) null.f }) } catch(e){ seen.push(e.constructor.name) } [4,5].forEach(x=>seen.push(x)); out.push(seen.join()); }
        \\print(out.join('|'));
    ,
        \\cb >forEach |getter|inner >map >outer >forEach |2,4,6|1,2,3|next2|cmp >sort |150|object|10|14,15,16|10|2|false|true|1,3|1,1,2,2|2|25|a1b3c|{"a":2,"b":[3,4]}|{"a":2,"b":[4,6]}|31|1,2|cb3 >forEach |get 0 >forEach >call |cb4 >forEach >call |10,20|1,2|1,2|3,6|2,4,6|ABC|aXc|40000|8|2,-1,6|1|1,2,TypeError,4,5
        \\
    );
}

test "promise reaction handlers run on the resident host Machine: stacks, throws, receivers, exotic handlers, nesting and collection" {
    try helpers.expectPrintsFresh(
        \\const log=[]; const P=(...a)=>log.push(a.join(' '));
        \\function st(e){ return String(e.stack).split('\n').map(l=>(/at (\w+)/.exec(l)||[])[1]).filter(Boolean).join('>') }
        \\Promise.resolve(1).then(function h1(v){ P('1',v,st(new Error('in h1'))) });
        \\Promise.reject(new RangeError('r')).catch(function h2(e){ P('2',e.constructor.name) });
        \\Promise.resolve(2).then(function h3(){ throw new TypeError('boom') }).catch(e=>P('3',e.message,st(e)));
        \\Promise.resolve(3).then(Math.sqrt.bind(null)).then(v=>P('4',v));
        \\Promise.resolve(4).then(new Proxy(function(v){ return v*2 },{})).then(v=>P('5',v));
        \\Promise.resolve(5).then(function(){ return this===undefined?'strict-undef':typeof this }).then(v=>P('6',v));
        \\Promise.resolve(6).then(function(){ 'use strict'; return this===undefined }).then(v=>P('7',v));
        \\Promise.resolve(7).then(v=>[1,2,3].map(x=>x+v).join()).then(v=>P('8',v));
        \\Promise.resolve(8).then(async v=>{ await null; return v+1 }).then(v=>P('9',v));
        \\Promise.resolve(9).then(function*(v){ yield v }).then(g=>P('10',g.next().value));
        \\Promise.resolve(10).then(v=>{ Promise.resolve().then(()=>P('11b nested')); P('11a',v) });
        \\Promise.resolve(11).then(function rec(v){ return v>20?v:Promise.resolve(v+1).then(rec) }).then(v=>P('12',v));
        \\Promise.resolve(12).then(function(a,b){ return arguments.length }).then(v=>P('13',v));
        \\Promise.resolve(13).finally(function f(){ P('14 finally',arguments.length) }).then(v=>P('14b',v));
        \\Promise.all([1,Promise.resolve(2),new Promise(r=>r(3))]).then(v=>P('15',v.join()));
        \\Promise.race([new Promise(()=>{}),Promise.resolve('win')]).then(v=>P('16',v));
        \\Promise.allSettled([Promise.reject(1),2]).then(v=>P('17',JSON.stringify(v)));
        \\Promise.any([Promise.reject(1),Promise.resolve(9)]).then(v=>P('18',v));
        \\class MyP extends Promise{} MyP.resolve(1).then(v=>v+1).then(v=>P('19',v));
        \\({ then(res){ res('thenable') } }), Promise.resolve({ then(res){ res('thenable') } }).then(v=>P('20',v));
        \\(async()=>{ try { await Promise.reject(new Error('aw')) } catch(e){ P('21',e.message) } let s=0; for(let i=0;i<50;i++) s+=await Promise.resolve(i).then(x=>x*2); P('22',s) })();
        \\function deep(n){ return n===0?Promise.resolve(0):Promise.resolve(n).then(v=>deep(v-1)) } deep(300).then(v=>P('23',v));
        \\Promise.resolve().then(function inf(){ function r(){ return r() } try { r() } catch(e){ P('24',typeof e) } });
        \\let big=[]; Promise.resolve().then(()=>{ for(let i=0;i<30000;i++) big.push({i}); P('25',big.length) });
        \\Promise.resolve().then(()=>{}).then(()=>{}).then(()=>{}).then(()=>{}).then(()=>{}).then(()=>{}).then(()=>new Promise(r=>r())).then(()=>new Promise(r=>r())).then(()=>new Promise(r=>r())).then(()=>new Promise(r=>r())).then(()=>(async()=>{ for(let i=0;i<400;i++) await null; print(log.join('|')) })());
    ,
        \\1 1 h1|2 RangeError|11a 10|14 finally 0|21 aw|24 object|25 30000|3 boom h3|4 1.7320508075688772|5 8|6 object|7 true|8 8,9,10|10 9|11b nested|13 1|15 1,2,3|16 win|17 [{"status":"rejected","reason":1},{"status":"fulfilled","value":2}]|18 9|19 2|20 thenable|9 9|14b 13|12 21|22 2450
        \\
    );
}

test "Promise.prototype.then takes the default species only while constructor and @@species are the untouched intrinsics" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\(async()=>{
        \\  // default species
        \\  out.push((await Promise.resolve(1).then(x=>x+1)));
        \\  // own constructor on the instance
        \\  { const p=Promise.resolve(1); let n=0; p.constructor={ [Symbol.species]: function(ex){ n++; return new Promise(ex) } }; const q=p.then(x=>x); out.push(n, q instanceof Promise); }
        \\  // subclass
        \\  { class MyP extends Promise{} const q=MyP.resolve(1).then(x=>x); out.push(q instanceof MyP, q.constructor===MyP); }
        \\  // subclass with species pointing back at Promise
        \\  { class P2 extends Promise{ static get [Symbol.species](){ return Promise } } const q=P2.resolve(1).then(x=>x); out.push(q instanceof P2, q.constructor===Promise); }
        \\  // species undefined / null -> default
        \\  { class P3 extends Promise{ static get [Symbol.species](){ return undefined } } const q=P3.resolve(1).then(x=>x); out.push(q.constructor===Promise); }
        \\  // constructor getter on the prototype is observed, in order
        \\  { const log=[]; const d=Object.getOwnPropertyDescriptor(Promise.prototype,'constructor'); Object.defineProperty(Promise.prototype,'constructor',{get(){ log.push('ctor'); return Promise },configurable:true}); Promise.resolve(1).then(x=>x); Object.defineProperty(Promise.prototype,'constructor',d); out.push(log.join()); }
        \\  // replaced @@species getter on Promise is observed
        \\  { const log=[]; const d=Object.getOwnPropertyDescriptor(Promise,Symbol.species); Object.defineProperty(Promise,Symbol.species,{get(){ log.push('species'); return this },configurable:true}); Promise.resolve(1).then(x=>x); Promise.resolve(2).finally(()=>{}); Object.defineProperty(Promise,Symbol.species,d); out.push(log.join()); Promise.resolve(1).then(x=>x); out.push(log.length); }
        \\  // constructor replaced by a non-object / undefined
        \\  { const p=Promise.resolve(1); p.constructor=undefined; out.push(p.then(x=>x) instanceof Promise); const r=Promise.resolve(1); r.constructor=1; try { r.then(x=>x); out.push('no') } catch(e){ out.push(e.constructor.name) } }
        \\  // prototype swapped
        \\  { const p=Promise.resolve(1); Object.setPrototypeOf(p,{ then: Promise.prototype.then, constructor: { [Symbol.species]: function(ex){ out.push('custom'); return new Promise(ex) } } }); p.then(x=>x); }
        \\  // self resolution still throws
        \\  { let res; const p=new Promise(r=>{ res=r }); res(p); try { await p; out.push('no') } catch(e){ out.push(e.constructor.name) } }
        \\  // resolving with -0 / NaN / an equal-looking object
        \\  { out.push(Object.is(await Promise.resolve(-0),-0), Number.isNaN(await Promise.resolve(NaN))); }
        \\  // typed array species unchanged
        \\  { const t=new Uint8Array(4); out.push(t.subarray(1).length, t.slice(1).constructor===Uint8Array, t.map(x=>x).length); class T extends Uint8Array{} const u=new T(4); out.push(u.subarray(1) instanceof T, u.filter(()=>true) instanceof T); }
        \\  print(out.join('|'));
        \\})();
    ,
        \\2|1|true|true|true|false|true|true|ctor|species,species,species|3|true|TypeError|custom|TypeError|true|true|3|true|4|true|true
        \\
    );
}

test "native closures share one remembered layout without sharing property changes, across collections that release shapes" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\// resolving functions keep independent own properties
        \\{ let r1,r2; new Promise((a,b)=>{ r1=a; r2=b }); r1.extra=1; Object.defineProperty(r1,'name',{value:'changed'}); out.push(r1.name,r2.name===''?'empty':r2.name,r1.length,r2.length,'extra' in r2, Object.getOwnPropertyNames(r1).join(), Object.getOwnPropertyNames(r2).join()); delete r2.length; let r3; new Promise(a=>{ r3=a }); out.push(r3.length, 'length' in r2 ? Object.getOwnPropertyNames(r2).join() : 'gone', Object.getOwnPropertyNames(r3).join()); }
        \\// survive collections that release shapes
        \\{ let keep=[]; for(let round=0;round<6;round++){ let tmp=[]; for(let i=0;i<20000;i++){ const o={}; o['k'+(i%50)+round]=i; tmp.push(o) } tmp=null; let r; new Promise(a=>{ r=a }); keep.push(r.length+':'+Object.getOwnPropertyNames(r).join()) } out.push([...new Set(keep)].join(';')); }
        \\// a changed Function.prototype for a fresh realm-like prototype swap
        \\{ let r; new Promise(a=>{ r=a }); const proto=Object.getPrototypeOf(r); out.push(proto===Function.prototype); Object.setPrototypeOf(r,null); let r2; new Promise(a=>{ r2=a }); out.push(Object.getPrototypeOf(r2)===Function.prototype, typeof r2.call); }
        \\print(out.join('|'));
    ,
        \\changed|empty|1|1|false|length,name,extra|length,name|1|name|length,name|1:length,name|true|true|function
        \\
    );
}

test "an async function resumes on resident shells: await loops, rejected resumes, nesting, captured loop bindings, interleaving, collection and stacks" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\function st(e){ return String(e.stack).split('\n').map(l=>(/at (\w+)/.exec(l)||[])[1]).filter(Boolean).join('>') }
        \\async function id(x){ return x }
        \\async function loop(n){ let s=0; for(let i=0;i<n;i++){ s+=await i; s+=await id(i) } return s }
        \\async function rej(x){ throw new RangeError('r'+x) }
        \\async function catching(){ let s=''; for(let i=0;i<4;i++){ try { s+=await (i&1?rej(i):id(i)) } catch(e){ s+='['+e.message+']' } finally { s+=';' } } return s }
        \\async function nested(d){ return d===0?0:1+await nested(d-1) }
        \\async function closures(){ const fs=[]; for(let i=0;i<3;i++){ await null; fs.push(()=>i*10) } let j=0; await null; return fs.map(f=>f()).join()+':'+(j++) }
        \\async function stackAfter(){ await null; await null; return st(new Error('here')) }
        \\async function thenable(){ return await { then(res){ res('th') } } }
        \\async function rejectedThenable(){ try { await { then(_,rej){ rej(new TypeError('tt')) } } } catch(e){ return e.constructor.name } }
        \\async function args(a,b){ await null; return arguments.length+':'+a+':'+b+':'+(this===undefined) }
        \\class K{ #v=5; async m(x){ await null; return this.#v+x } static async s(){ await null; return 's' } }
        \\async function gcLoop(){ let keep=[]; for(let i=0;i<300;i++){ const o={i,pad:new Array(50).fill(i)}; await null; keep.push(o.i+o.pad[49]) } return keep.length+':'+keep[299] }
        \\async function manyLocals(){ let a=1,b=2,c=3,d=4; a+=await 1; b+=await a; c+=await b; d+=await c; const [x,y]=await [a,b]; const {p,q=7}=await {p:c}; return [a,b,c,d,x,y,p,q].join() }
        \\async function awaitInArgs(){ const f=(a,b,c)=>a+b+c; return f(await 1, await 2, await 3)+[await 4, await 5].length }
        \\async function finallyAwait(){ let s=''; try { try { await null; throw 1 } finally { s+=await 'f' } } catch(e){ s+=e } return s }
        \\async function earlyReturn(n){ for(let i=0;;i++){ if(await i===n) return 'ret'+i } }
        \\async function reenter(){ const order=[]; const a=(async()=>{ order.push('a1'); await null; order.push('a2'); await null; order.push('a3') })(); const b=(async()=>{ order.push('b1'); await null; order.push('b2') })(); await a; await b; return order.join() }
        \\async function throwAfterAwait(){ await null; await null; null.x }
        \\async function arrowThis(){ const self={v:3, async run(){ const g=async()=>{ await null; return this.v }; return await g() } }; return self.run() }
        \\async function withGenerators(){ function* g(){ yield 1; yield 2 } let s=0; for(const v of g()){ s+=await v } const ag=(async function*(){ yield 10; yield 20 })(); for await (const v of ag) s+=v; return s }
        \\async function deepLoop(){ let s=0; for(let i=0;i<5000;i++) s+=await 1; return s }
        \\(async()=>{
        \\  out.push(await loop(10), await catching(), await nested(60), await closures(), await stackAfter(), await thenable(), await rejectedThenable());
        \\  out.push(await args.call(undefined,1), await new K().m(2), await K.s(), await gcLoop(), await manyLocals(), await awaitInArgs(), await finallyAwait(), await earlyReturn(7), await reenter());
        \\  try { await throwAfterAwait(); out.push('no') } catch(e){ out.push(e.constructor.name, st(e)) }
        \\  out.push(await arrowThis(), await withGenerators(), await deepLoop());
        \\  const p=loop(3); const q=loop(4); out.push((await Promise.all([p,q])).join());
        \\  print(out.join('|'));
        \\})();
    ,
        \\90|0;[r1];2;[r3];|60|0,10,20:0|stackAfter|th|TypeError|1:1:undefined:false|7|s|300:598|2,4,7,11,2,4,7,7|8|f1|ret7|a1,b1,a2,b2,a3|TypeError|throwAfterAwait|3|33|5000|6,12
        \\
    );
}

test "an async generator body resumes on resident shells: awaits, yields, delegation, throw and return completions, queued requests and collection" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\async function* count(n){ for(let i=0;i<n;i++) yield i }
        \\async function* awaiting(n){ let s=0; for(let i=0;i<n;i++){ s+=await i; yield s } return 'done' }
        \\async function* withTry(){ try { yield 1; yield await Promise.reject(new RangeError('x')) } catch(e){ yield 'caught '+e.message } finally { yield 'fin' } }
        \\async function* delegating(){ const r=yield* awaiting(3); yield 'r='+r; yield* [7,8]; yield* (function*(){ yield 9 })() }
        \\async function* throwing(){ yield 1; throw new TypeError('t') }
        \\async function* returns(){ try { yield 1; yield 2 } finally { out.push('cleanup') } }
        \\async function* echo(){ let v; while(true){ v=yield v; if(v===undefined) break } return 'end' }
        \\async function* closures(){ for(let i=0;i<3;i++){ yield ()=>i } }
        \\async function* gcy(){ for(let i=0;i<200;i++){ const o={i,p:new Array(40).fill(i)}; yield o.i+o.p[39] } }
        \\(async()=>{
        \\  { let s=0; for await (const x of count(50)) s+=x; out.push(s); }
        \\  { const r=[]; for await (const x of awaiting(5)) r.push(x); out.push(r.join()); }
        \\  { const r=[]; for await (const x of withTry()) r.push(x); out.push(r.join()); }
        \\  { const r=[]; for await (const x of delegating()) r.push(x); out.push(r.join()); }
        \\  { const g=throwing(); const a=await g.next(); try { await g.next(); out.push('no') } catch(e){ out.push(a.value, e.constructor.name) } out.push(JSON.stringify(await g.next())); }
        \\  { const g=returns(); await g.next(); out.push(JSON.stringify(await g.return(5)), JSON.stringify(await g.next())); }
        \\  { const g=returns(); await g.next(); try { await g.throw(new Error('th')) } catch(e){ out.push(e.message) } }
        \\  { const g=echo(); await g.next(); out.push((await g.next('a')).value,(await g.next('b')).value,JSON.stringify(await g.next())); }
        \\  { const fs=[]; for await (const f of closures()) fs.push(f); out.push(fs.map(f=>f()).join()); }
        \\  { let s=0; for await (const x of gcy()) s+=x; out.push(s); }
        \\  { const g=count(3); const ps=[g.next(),g.next(),g.next(),g.next()]; out.push((await Promise.all(ps)).map(r=>r.done?'D':r.value).join()); }
        \\  { const a=awaiting(4), b=awaiting(4); const r=[]; for(let i=0;i<4;i++){ r.push((await a.next()).value,(await b.next()).value) } out.push(r.join()); }
        \\  { const g=count(2); for await (const x of g){ break } out.push(JSON.stringify(await g.next())); }
        \\  print(out.join('|'));
        \\})();
    ,
        \\1225|0,1,3,6,10|1,caught x,fin|0,1,3,r=done,7,8,9|1|TypeError|{"done":true}|cleanup|{"value":5,"done":true}|{"done":true}|cleanup|th|a|b|{"value":"end","done":true}|0,1,2|39800|0,1,2,D|0,0,1,1,3,3,6,6|{"done":true}
        \\
    );
}

test "promise combinators take the intrinsic resolve and then directly only when nothing could observe the call" {
    try helpers.expectPrintsFresh(
        \\const out=[]; const log=[];
        \\(async()=>{
        \\  out.push((await Promise.all([1,Promise.resolve(2),new Promise(r=>r(3)),{then(r){ r(4) }}])).join());
        \\  out.push(JSON.stringify(await Promise.allSettled([1,Promise.reject(new Error('e')),Promise.resolve(3)])).length);
        \\  out.push(await Promise.any([Promise.reject(1),2]), await Promise.race([new Promise(()=>{}),5]));
        \\  // patched then on one instance is called, in order, with the element functions
        \\  { const p=Promise.resolve('p'); p.then=function(f,r){ log.push('own-then:'+typeof f+typeof r); return Promise.prototype.then.call(this,f,r) }; out.push((await Promise.all([p,1])).join()); }
        \\  // patched Promise.prototype.then is observed for every element, then restored
        \\  { const orig=Promise.prototype.then; let n=0; Promise.prototype.then=function(f,r){ n++; return orig.call(this,f,r) }; const pending=Promise.all([Promise.resolve(1),2,3]); Promise.prototype.then=orig; out.push((await pending).join(), n); }
        \\  // then getter on the prototype chain is read once per element
        \\  { const d=Object.getOwnPropertyDescriptor(Promise.prototype,'then'); let gets=0; Object.defineProperty(Promise.prototype,'then',{get(){ gets++; return d.value },configurable:true}); const pending=Promise.all([1,2]); Object.defineProperty(Promise.prototype,'then',d); out.push((await pending).join(), gets); }
        \\  // patched Promise.resolve is called per element with C as this
        \\  { const orig=Promise.resolve; let calls=0, thisOk=true; Promise.resolve=function(v){ calls++; thisOk=thisOk&&this===Promise; return orig.call(this,v) }; const pending=Promise.all([1,Promise.resolve(2)]); Promise.resolve=orig; out.push((await pending).join(), calls, thisOk); }
        \\  // constructor getter on an element is observed by PromiseResolve
        \\  { const p=Promise.resolve(7); let reads=0; Object.defineProperty(p,'constructor',{get(){ reads++; return Promise }}); out.push((await Promise.all([p])).join(), reads); }
        \\  // an element of another constructor is wrapped, not returned
        \\  { class MyP extends Promise{} const m=MyP.resolve(9); let thens=0; const ot=m.then; m.then=function(f,r){ thens++; return ot.call(this,f,r) }; out.push((await Promise.all([m])).join(), thens); out.push((await MyP.all([Promise.resolve(1),2])).join(), (MyP.all([1]) instanceof MyP)); }
        \\  // species on an element changes the derived promise only
        \\  { const p=Promise.resolve(1); let made=0; p.constructor={ [Symbol.species]: function(ex){ made++; return new Promise(ex) } }; out.push((await Promise.all([p])).join(), made); }
        \\  // a throwing resolve closes the iterator and rejects
        \\  { const orig=Promise.resolve; let closed=0; Promise.resolve=function(){ throw new RangeError('rz') }; const it={ [Symbol.iterator](){ return { next(){ return {value:1,done:false} }, return(){ closed++; return {} } } } }; const pending=Promise.all(it); Promise.resolve=orig; try { await pending; out.push('no') } catch(e){ out.push(e.constructor.name, closed) } }
        \\  // a non-callable then rejects
        \\  { const p=Promise.resolve(1); p.then=5; try { await Promise.all([p]); out.push('no') } catch(e){ out.push(e.constructor.name) } }
        \\  // rejection order and values
        \\  { try { await Promise.all([Promise.reject(new TypeError('first')),Promise.reject(new RangeError('second'))]) } catch(e){ out.push(e.message) } }
        \\  { try { await Promise.any([Promise.reject(1),Promise.reject(2)]) } catch(e){ out.push(e.constructor.name, e.errors.join()) } }
        \\  // stack of a getter that throws under Promise.all keeps the native frames
        \\  { const bad={ get then(){ throw new Error('g') } }; const p=Promise.resolve(1); Object.defineProperty(p,'then',{get(){ const s=String(new Error('x').stack); log.push(/all/.test(s)?'in-all':'no-all'); return Promise.prototype.then }}); out.push((await Promise.all([p])).join()); try { await Promise.all([bad]) } catch(e){ out.push('thenable-get:'+e.message) } }
        \\  // large input and reentrancy
        \\  { const many=[]; for(let i=0;i<500;i++) many.push(i&1?Promise.resolve(i):i); const r=await Promise.all(many); out.push(r.length, r[499]); }
        \\  { const r=await Promise.all([Promise.all([1,2]),Promise.allSettled([3]),Promise.race([4])]); out.push(JSON.stringify(r)); }
        \\  out.push(log.join(';'));
        \\  print(out.join('|'));
        \\})();
    ,
        \\1,2,3,4|101|2|5|p,1|1,2,3|3|1,2|2|1,2|3|true|7|2|9|1|1,2|true|1|1|RangeError|1|TypeError|first|AggregateError|1,2|1|thenable-get:g|500|499|[[1,2],[{"status":"fulfilled","value":3}],4]|own-then:functionfunction;in-all
        \\
    );
}

test "promise combinators step a pristine builtin iterator natively and every other iterator through its observable protocol" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\(async()=>{
        \\  out.push((await Promise.all(new Set([1,2,2,3]))).join(), (await Promise.all(new Map([[1,2]]).values())).join(), (await Promise.all('ab')).join(''));
        \\  out.push((await Promise.all((function*(){ yield 1; yield Promise.resolve(2) })())).join());
        \\  out.push((await Promise.all([1,,3])).map(String).join(), (await Promise.all(new Uint8Array([4,5]))).join());
        \\  out.push((await Promise.all((function(){ return arguments })(6,7))).join());
        \\  // a patched %ArrayIteratorPrototype%.next is called for every step
        \\  { const AIP=Object.getPrototypeOf([][Symbol.iterator]()); const orig=AIP.next; let n=0; AIP.next=function(){ n++; return orig.call(this) }; const pending=Promise.all([1,2,3]); AIP.next=orig; out.push((await pending).join(), n); }
        \\  // a patched Array.prototype[Symbol.iterator] supplies the elements
        \\  { const orig=Array.prototype[Symbol.iterator]; Array.prototype[Symbol.iterator]=function*(){ yield 'x'; yield 'y' }; const pending=Promise.all([1,2,3]); Array.prototype[Symbol.iterator]=orig; out.push((await pending).join()); }
        \\  // the array grows while a then getter runs
        \\  { const a=[null,2]; const p=Promise.resolve(1); Object.defineProperty(p,'then',{get(){ if(a.length<4) a.push(a.length+1); return Promise.prototype.then }}); a[0]=p; out.push((await Promise.all(a)).join()); }
        \\  // a custom iterator: next/done/value getters observed in order, return on a later throw
        \\  { const log=[]; const it={ i:0, [Symbol.iterator](){ return this }, next(){ log.push('next'); const i=this.i++; return { get done(){ log.push('done'); return i>=2 }, get value(){ log.push('value'); return i } } }, return(){ log.push('return'); return {} } }; out.push((await Promise.all(it)).join(), log.join(',')); }
        \\  { const it={ [Symbol.iterator](){ return this }, next(){ throw new RangeError('n') }, return(){ out.push('closed?') } }; try { await Promise.all(it); } catch(e){ out.push(e.constructor.name) } }
        \\  { const p=new Proxy([1,2],{}); out.push((await Promise.all(p)).join()); }
        \\  { out.push((await Promise.allSettled([1,2])).map(r=>r.status[0]).join(''), await Promise.any([1,2]), await Promise.race([1,2])); }
        \\  { try { await Promise.all(5) } catch(e){ out.push(e.constructor.name) } }
        \\  print(out.join('|'));
        \\})();
    ,
        \\1,2,3|2|ab|1,2|1,undefined,3|4,5|6,7|1,2,3|4|x,y|1,2,3|0,1|next,done,value,next,done,value,next,done|RangeError|1,2|ff|1|1|TypeError
        \\
    );
}

test "for await over a sync iterable steps an intrinsic array iterator natively and keeps every tick and observable read" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\(async()=>{
        \\  { let s=0; for await (const x of [1,2,3]) s+=x; out.push(s); }
        \\  { const r=[]; for await (const x of [Promise.resolve('a'),'b',{then(res){ res('c') }}]) r.push(x); out.push(r.join('')); }
        \\  { const r=[]; try { for await (const x of [1,Promise.reject(new RangeError('rj')),3]) r.push(x) } catch(e){ r.push(e.message) } out.push(r.join()); }
        \\  { const r=[]; for await (const x of [1,,3]) r.push(String(x)); out.push(r.join()); }
        \\  { const r=[]; for await (const x of new Set([1,2])) r.push(x); for await (const x of 'ab') r.push(x); for await (const [k,v] of new Map([[1,2]])) r.push(k+v); out.push(r.join()); }
        \\  { const r=[]; for await (const x of (function*(){ yield 1; yield 2 })()) r.push(x); out.push(r.join()); }
        \\  // break closes the sync iterator through return
        \\  { let closed=0; const it={ i:0, [Symbol.iterator](){ return this }, next(){ return {value:this.i++,done:false} }, return(){ closed++; return {} } }; for await (const x of it){ if(x===2) break } out.push(closed); }
        \\  // patched %ArrayIteratorPrototype%.next is observed
        \\  { const AIP=Object.getPrototypeOf([][Symbol.iterator]()); const orig=AIP.next; let n=0; AIP.next=function(){ n++; return orig.call(this) }; let s=0; for await (const x of [1,2]) s+=x; AIP.next=orig; out.push(s, n); }
        \\  // the array changes during iteration
        \\  { const a=[1,2,3]; const r=[]; for await (const x of a){ r.push(x); if(x===1) a.push(4); if(x===2) a.length=3 } out.push(r.join()); }
        \\  // order against other microtasks
        \\  { const order=[]; const p=(async()=>{ for await (const x of ['a','b']) order.push(x) })(); Promise.resolve().then(()=>order.push(1)).then(()=>order.push(2)).then(()=>order.push(3)).then(()=>order.push(4)).then(()=>order.push(5)); await p; await null; await null; out.push(order.join('')); }
        \\  // direct use of the async-from-sync wrapper through yield*
        \\  { async function* g(){ yield* [10,20]; yield* new Set([30]) } const r=[]; for await (const x of g()) r.push(x); out.push(r.join()); }
        \\  { const typed=[]; for await (const x of new Uint8Array([7,8])) typed.push(x); out.push(typed.join()); }
        \\  { let s=0; const big=[]; for(let i=0;i<2000;i++) big.push(i); for await (const x of big) s+=x; out.push(s); }
        \\  print(out.join('|'));
        \\})();
    ,
        \\6|abc|1,rj|1,undefined,3|1,2,a,b,3|1,2|1|3|3|1,2,3|1a23b45|10,20,30|7,8|1999000
        \\
    );
}

test "the async-from-sync wrapper settles its own promise directly: abrupt next, rejected values, closing, return and throw" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\(async()=>{
        \\  // rejection paths of the wrapper: next throws, value is a rejected promise (closes the iterator), done getter throws
        \\  { let closed=0; const it={ [Symbol.iterator](){ return { i:0, next(){ if(this.i++===1) throw new RangeError('nx'); return {value:1,done:false} }, return(){ closed++; return {} } } } }; try { for await (const x of it){} } catch(e){ out.push(e.message, closed) } }
        \\  { let closed=0; const it={ [Symbol.iterator](){ return { next(){ return {value:Promise.reject(new TypeError('rv')),done:false} }, return(){ closed++; return {} } } } }; try { for await (const x of it){} } catch(e){ out.push(e.message, closed) } }
        \\  { const it={ [Symbol.iterator](){ return { next(){ return { get done(){ throw new EvalError('dg') }, value:1 } } } } }; try { for await (const x of it){} } catch(e){ out.push(e.message) } }
        \\  { const it={ [Symbol.iterator](){ return { next(){ return 5 } } } }; try { for await (const x of it){} } catch(e){ out.push(e.constructor.name) } }
        \\  // an array whose element getter throws, and a rejected element in an array
        \\  { const a=[1]; Object.defineProperty(a,1,{get(){ throw new URIError('eg') },enumerable:true}); a.length=2; try { for await (const x of a){} } catch(e){ out.push(e.message) } }
        \\  { try { for await (const x of [Promise.reject(new SyntaxError('re'))]){} } catch(e){ out.push(e.message) } }
        \\  // manual use of the wrapper: next/return/throw results and their promise identity
        \\  { async function* g(){ yield* (function*(){ try { yield 1; yield 2 } finally { out.push('fin') } })() } const it=g(); const a=await it.next(); const r=await it.return('R'); const d=await it.next(); out.push(JSON.stringify(a),JSON.stringify(r),JSON.stringify(d)); }
        \\  { async function* g(){ try { yield* [1,2,3] } catch(e){ yield 'caught:'+e } } const it=g(); await it.next(); try { const t=await it.throw('T'); out.push(JSON.stringify(t)) } catch(e){ out.push('thrown:'+(e&&e.constructor?e.constructor.name:e)) } }
        \\  // unhandled-rejection free: a rejected step that is caught later
        \\  { const it=[Promise.reject(1)][Symbol.iterator](); const w=(async function*(){ yield* { [Symbol.iterator](){ return it } } })(); const p=w.next(); p.catch(e=>out.push('late:'+e)); await null; await null; await null; }
        \\  // a subclassed/patched global Promise does not change the wrapper's promises
        \\  { const P=globalThis.Promise; let made=0; globalThis.Promise=class extends P{ constructor(ex){ super(ex); made++ } }; let s=0; for await (const x of [1,2]) s+=x; globalThis.Promise=P; out.push(s, made); }
        \\  print(out.join('|'));
        \\})();
    ,
        \\nx|0|rv|1|dg|TypeError|eg|re|fin|{"value":1,"done":false}|{"value":"R","done":true}|{"done":true}|{"value":"caught:TypeError: throw is not a method","done":false}|late:1|3|0
        \\
    );
}

test "intrinsic prototypes do not follow a replaced globalThis.Function, Object, Array or Promise" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\const FP=Object.getPrototypeOf(function(){}), OP=Object.prototype, AP=Array.prototype, PP=Promise.prototype;
        \\const saved={Function:globalThis.Function,Object:globalThis.Object,Array:globalThis.Array,Promise:globalThis.Promise};
        \\(async()=>{
        \\  globalThis.Function=function FakeF(){};
        \\  { let r; new saved.Promise(a=>{ r=a }); out.push(Object.getPrototypeOf(r)===FP); let seen; await { then(res){ seen=res; res(1) } }; out.push(Object.getPrototypeOf(seen)===FP); }
        \\  { const f=()=>1; async function af(){} function* g(){} out.push(Object.getPrototypeOf(f)===FP, Object.getPrototypeOf(Object.getPrototypeOf(af))===FP, Object.getPrototypeOf(Object.getPrototypeOf(g))===FP); }
        \\  { const { proxy, revoke }=Proxy.revocable({}, {}); out.push(Object.getPrototypeOf(revoke)===FP); }
        \\  { const b=(function(){}).bind(null); out.push(Object.getPrototypeOf(b)===FP); class K{} out.push(Object.getPrototypeOf(K)===FP); }
        \\  globalThis.Function=saved.Function;
        \\  globalThis.Object=function FakeO(){};
        \\  { const o={}; out.push(saved.Object.getPrototypeOf(o)===OP, saved.Object.getPrototypeOf({a:1})===OP, saved.Object.getPrototypeOf(JSON.parse('{}'))===OP); const it=[1][Symbol.iterator]().next(); out.push(saved.Object.getPrototypeOf(it)===OP); }
        \\  globalThis.Object=saved.Object;
        \\  globalThis.Array=function FakeA(){};
        \\  { out.push(Object.getPrototypeOf([])===AP, Object.getPrototypeOf([1].map(x=>x))===AP, Object.getPrototypeOf('a,b'.split(','))===AP, Object.getPrototypeOf(JSON.parse('[1]'))===AP, Object.getPrototypeOf(await saved.Promise.all([1]))===AP); (function(...rest){ out.push(Object.getPrototypeOf(rest)===AP) })(1); }
        \\  globalThis.Array=saved.Array;
        \\  globalThis.Promise=function FakeP(){};
        \\  { async function af(){ return 1 } const p=af(); out.push(Object.getPrototypeOf(p)===PP, (await p)); async function* ag(){ yield 1 } const q=ag().next(); out.push(Object.getPrototypeOf(q)===PP); let s=0; for await (const x of [1,2]) s+=x; out.push(s); }
        \\  globalThis.Promise=saved.Promise;
        \\  print(out.join());
        \\})().catch(e=>print('ERR', e && e.message, out.join()));
    ,
        \\true,true,true,true,true,true,true,true,true,true,true,true,true,true,true,true,true,true,true,1,true,3
        \\
    );
}

test "a for-of steps a parked generator as a frame of its own loop: yields, returns, throws, breaks, delegation, reentry, nesting and collection" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\function st(e){ return String(e.stack).split('\n').map(l=>(/at (\w+)/.exec(l)||[])[1]).filter(Boolean).join('>') }
        \\function* count(n){ for(let i=0;i<n;i++) yield i }
        \\{ let s=0; for(const x of count(100)) s+=x; out.push(s); }
        \\function* withTry(){ try { yield 1; yield 2; throw new RangeError('boom') } catch(e){ yield 'c:'+e.message } finally { yield 'f' } }
        \\out.push([...withTry()].join(), (()=>{ const r=[]; for(const x of withTry()) r.push(x); return r.join() })());
        \\function* thrower(){ yield 1; yield 2; throw new TypeError('t3') }
        \\{ const r=[]; try { for(const x of thrower()) r.push(x) } catch(e){ r.push(e.message, st(e)) } out.push(r.join()); }
        \\{ const g=thrower(); const r=[]; try { for(const x of g) r.push(x) } catch(e){} r.push(JSON.stringify(g.next())); out.push(r.join()); }
        \\function* early(){ try { yield 1; yield 2; yield 3 } finally { out.push('cleanup') } }
        \\{ for(const x of early()){ if(x===2) break } }
        \\{ const g=early(); for(const x of g){ if(x===1) continue; break } out.push(JSON.stringify(g.next())); }
        \\function* inner(){ yield 'a'; yield 'b'; return 'r' }
        \\function* outer(){ const v=yield* inner(); yield v; yield* [1,2]; yield* count(2) }
        \\{ const r=[]; for(const x of outer()) r.push(x); out.push(r.join()); }
        \\function* nested(){ for(const a of count(3)) for(const b of count(2)) yield a*10+b }
        \\{ const r=[]; for(const x of nested()) r.push(x); out.push(r.join()); }
        \\function* reent(){ const self=yield 0; let msg; try { self.next() } catch(e){ msg=e.constructor.name } yield msg }
        \\{ const g=reent(); g.next(); const a=g.next(g); out.push(a.value); }
        \\{ const g=count(5); const r=[]; for(const x of g){ r.push(x); if(x===1) r.push('n'+g.next().value) } out.push(r.join()); }
        \\function* callsDeep(){ function f(n){ return n===0?0:1+f(n-1) } yield f(50); yield [1,2,3].map(x=>x*2).join(); yield (()=>{ try { null.x } catch(e){ return 'caught' } })() }
        \\{ const r=[]; for(const x of callsDeep()) r.push(x); out.push(r.join('/')); }
        \\function* stackIn(){ yield st(new Error('in')) }
        \\function consumer(){ for(const x of stackIn()) return x }
        \\out.push(consumer());
        \\function* closures(){ for(let i=0;i<3;i++){ yield ()=>i } }
        \\{ const fs=[]; for(const f of closures()) fs.push(f); out.push(fs.map(f=>f()).join()); }
        \\function* gcy(){ for(let i=0;i<400;i++){ const o={i,p:new Array(40).fill(i)}; yield o.i+o.p[39] } }
        \\{ let s=0; for(const x of gcy()) s+=x; out.push(s); }
        \\function* args(a,b){ yield arguments.length; yield a+b; yield this===undefined?'u':typeof this }
        \\{ const r=[]; for(const x of args(1,2,3)) r.push(x); out.push(r.join()); }
        \\{ const o={ *m(){ yield this.k; yield this.k+1 }, k:7 }; const r=[]; for(const x of o.m()) r.push(x); out.push(r.join()); }
        \\function* retVal(){ yield 1; return 9 }
        \\{ const g=retVal(); const r=[]; for(const x of g) r.push(x); r.push(JSON.stringify(g.next())); const [p,q]=retVal(); r.push(p,q); out.push(r.join()); }
        \\function* inf(){ let i=0; while(true) yield i++ }
        \\{ let s=0; for(const x of inf()){ if(x>1000) break; s+=x } out.push(s); }
        \\function* rec(n){ if(n>0){ yield n; yield* rec(n-1) } }
        \\{ const r=[]; for(const x of rec(5)) r.push(x); out.push(r.join()); }
        \\function* deepFor(n){ if(n===0){ yield 0; return } for(const x of deepFor(n-1)) yield x+1 }
        \\{ const r=[]; for(const x of deepFor(40)) r.push(x); out.push(r.join()); }
        \\{ function* g2(){ yield 1; yield 2 } const it=g2(); const r=[]; for(const x of it){ r.push(x); try { for(const y of it) r.push('i'+y) } catch(e){ r.push(e.constructor.name) } } out.push(r.join()); }
        \\{ function* lab(){ outerL: for(let i=0;i<3;i++){ for(let j=0;j<3;j++){ if(j===1) continue outerL; yield i+':'+j } } } out.push([...lab()].join(), (()=>{ const r=[]; for(const x of lab()) r.push(x); return r.join() })()); }
        \\print(out.join('|'));
    ,
        \\4950|1,2,c:boom,f|1,2,c:boom,f|1,2,t3,thrower|1,2,{"done":true}|cleanup|cleanup|{"done":true}|a,b,r,1,2,0,1|0,1,10,11,20,21|TypeError|0,1,n2,3,4|50/2,4,6/caught|stackIn>consumer|0,1,2|159600|3,3,object|7,8|1,{"done":true},1,|500500|5,4,3,2,1|40|1,i2|0:0,1:0,2:0|0:0,1:0,2:0
        \\
    );
}

test "plain call arities resume after nested fixed and wide operand calls" {
    try helpers.expectPrintsFresh(
        \\function count() { return arguments.length; }
        \\function pair(a, b) { return 10 * a + b; }
        \\function forward(a, b, c) { 'use strict'; return count(c, b, a); }
        \\const wide = 'count(' + Array(257).fill('0').join(',') + ')';
        \\print(eval(wide + ' + pair(forward(1, 2, 3), count()) + count(4)'));
    ,
        \\288
        \\
    );
}

test "tail calls use the selected closure's captures and plain receiver" {
    try helpers.expectPrintsFresh(
        \\function make(k) { return function(x) { return (this === globalThis ? k : 0) + x } }
        \\function strictTarget(x) { 'use strict'; return this === undefined ? x : 0 }
        \\function forward(f, x) { 'use strict'; return f(x) }
        \\const targets = [make(3), strictTarget, make(7)];
        \\let n = 0;
        \\for (let i = 0; i < 300; ++i) n += forward(targets[i % 3], 2);
        \\print(n);
        \\try { forward(x => { throw x }, 17) } catch (e) { print(e) }
    ,
        \\1600
        \\17
        \\
    );
}

test "tail calls evaluate surplus arguments and preserve observable arity" {
    try helpers.expectPrintsFresh(
        \\let effects = 0;
        \\function forward(f) { 'use strict'; return f(7, ++effects, ++effects) }
        \\function first(x) { return x }
        \\function observed(x) { return arguments.length + arguments[2] }
        \\function missing(x, y, z, w) { return w === undefined }
        \\for (let i = 0; i < 100; ++i) forward(first);
        \\print(forward(first), forward(observed), forward(missing), effects);
    ,
        \\7 207 true 206
        \\
    );
}

test "a strict tail call retires its caller and enters the callee from the frame below" {
    try helpers.expectPrintsFresh(
        \\'use strict';
        \\const out=[];
        \\function count(n,acc){ if(n===0) return acc; return count(n-1,acc+1) }
        \\out.push(count(1000000,0));
        \\function even(n){ if(n===0) return true; return odd(n-1) }
        \\function odd(n){ if(n===0) return false; return even(n-1) }
        \\out.push(even(1000001));
        \\function a0(){ return 'a0' } function a1(a){ return 'a1:'+a } function a3(a,b,c){ return 'a3:'+a+','+b+','+c }
        \\function a5(a,b,c,d,e){ return 'a5:'+[a,b,c,d,e].join() }
        \\function t0(){ return a0() } function t1(x){ return a1(x) } function t3(x){ return a3(x,x+1,x+2) } function t5(x){ return a5(x,2,3,4,5) }
        \\function under(x){ return a3(x) } function over(x){ return a1(x,2,3) }
        \\out.push([t0(),t1(1),t3(1),t5(1),under(1),over(1)].join(' '));
        \\function thisOf(){ return this===undefined?'undef':typeof this } function tt(){ return thisOf() }
        \\out.push(tt(), tt.call({}));
        \\function argsOf(){ return arguments.length+':'+Array.prototype.join.call(arguments) } function ta(a,b){ return argsOf(b,a) }
        \\out.push(ta(1,2));
        \\function keep(f){ return f }
        \\function mk(v){ var local=v*2; var f=function(){ return local }; return keep(f) }
        \\out.push(mk(21)());
        \\function leak(){ var a=arguments; return keep(a) }
        \\out.push(leak(7,8)[1]);
        \\function tn(x){ return Math.abs(x) } const bound=a1.bind(null,'b'); function tb(){ return bound() }
        \\const arrow=(x)=>x*3; function tar(x){ return arrow(x) }
        \\function* gen(x){ yield x } function tg(x){ return gen(x) }
        \\out.push(tn(-5), tb(), tar(4), tg(9).next().value);
        \\class K{} function tk(){ return K() }
        \\try { tk() } catch(e){ out.push(e.constructor.name) }
        \\function thrower(){ throw new Error('boom') }
        \\function guarded(){ try { return thrower() } catch(e){ return 'caught '+e.message } }
        \\function unguarded(){ return thrower() }
        \\function outer(){ try { return unguarded() } catch(e){ return 'outer '+e.message } }
        \\out.push(guarded(), outer());
        \\function Ctor(){ this.v=t1(5) }
        \\const obj={ get g(){ return t1('g') }, m(x){ return t3(x) } };
        \\out.push(new Ctor().v, obj.g, obj.m(3), [1,2,3].map(function(x){ return a1(x) }).join('/'), t1(0)?'truthy':'falsy');
        \\function retObj(){ return { tag:'o' } } function F(){ return retObj() }
        \\out.push(new F().tag);
        \\function withDefault(a,b=a+1){ return a+b } function td(x){ return withDefault(x) }
        \\out.push(td(10));
        \\function p0(n){ if(n<=0) return 'done'; return p1(n-1) } function p1(n){ return p2(n,1,2) }
        \\function p2(n,a,b){ return p3(n,a,b,3) } function p3(n){ return p0(n-1) }
        \\out.push(p0(300000));
        \\function gcy(n,acc){ if(n===0) return acc.length; return gcy(n-1,[n,new Array(20).fill(n)]) }
        \\out.push(gcy(20000,[]));
        \\print(out.join('|'));
    ,
        \\1000000|false|a0 a1:1 a3:1,2,3 a5:1,2,3,4,5 a3:1,undefined,undefined a1:1|undef|undef|2:2,1|42|8|5|a1:b|12|9|TypeError|caught boom|outer boom|a1:5|a1:g|a3:3,4,5|a1:1/a1:2/a1:3|truthy|o|21|done|2
        \\
    );
}

test "a settled base constructor completes from the frameless return: primitive and object results, closures, growth, derived and nested construction" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\function P(x,y){ this.x=x; this.y=y }
        \\function RetPrim(v){ this.v=v; return 7 }
        \\function RetObj(v){ this.v=v; return { other:v } }
        \\function RetNull(v){ this.v=v; return null }
        \\function Early(v){ this.v=v; if(v>2) return; this.late=true }
        \\function Closes(v){ this.get=()=>v; this.v=v }
        \\function Grows(n){ for(let i=0;i<n;i++) this['k'+i]=i }
        \\function Nested(v){ this.inner=new P(v,v+1); this.sum=this.inner.x+this.inner.y }
        \\class Base{ constructor(v){ this.b=v } }
        \\class Derived extends Base{ constructor(v){ super(v); this.d=v*2 } }
        \\class DerivedRet extends Base{ constructor(v){ super(v); return { swapped:v } } }
        \\let s=0;
        \\for(let i=0;i<300;i++){
        \\  const p=new P(i,i+1); s+=p.x+p.y;
        \\  s+=new RetPrim(i).v; s+=new RetObj(i).other; s+=new RetNull(i).v;
        \\  const e=new Early(i%5); s+=e.v+(e.late?1:0);
        \\  s+=new Closes(i).get(); s+=Object.keys(new Grows(i%7)).length;
        \\  s+=new Nested(i).sum; const d=new Derived(i); s+=d.b+d.d; s+=new DerivedRet(i).swapped;
        \\}
        \\out.push(s);
        \\out.push(new RetObj(1) instanceof RetObj, new RetPrim(1) instanceof RetPrim, new RetNull(1) instanceof RetNull);
        \\out.push(Object.keys(new Grows(6)).join(''), Reflect.construct(P,[1,2]).y, new (P.bind(null,5))(6).y);
        \\function Throws(v){ this.v=v; if(v===3) throw new Error('t'+v) }
        \\{ let c=0; for(let i=0;i<6;i++){ try { new Throws(i) } catch(e){ c+=e.message==='t3'?10:100 } } out.push(c); }
        \\function Gc(i){ this.a=[i,new Array(30).fill(i)]; this.b={ i } }
        \\{ let t=0; for(let i=0;i<5000;i++){ const g=new Gc(i); t+=g.a[1][29]+g.b.i } out.push(t); }
        \\print(out.join('|'));
    ,
        \\540477|false|true|true|k0k1k2k3k4k5|2|6|10|24995000
        \\
    );
}

test "a prototype setter is remembered for a lone instance and its frame is built and retired in the handlers" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\class P{ #x=0; get x(){ return this.#x } set x(v){ this.#x=v } }
        \\{ const p=new P(); for(let i=0;i<2000;i++) p.x=p.x+1; out.push(p.x); }
        \\class Q{ constructor(){ this.log=[] } set v(a){ this.log.push(a); return 99 } set w(a){ const f=()=>a; this.log.push(f()) } }
        \\{ const q=new Q(); for(let i=0;i<5;i++){ q.v=i; q.w=i*10 } out.push(q.log.join(), (q.v=7)); }
        \\class T{ set t(a){ if(a===3) throw new Error('t'+a); this.last=a } }
        \\{ const t=new T(); let c=''; for(let i=0;i<6;i++){ try { t.t=i } catch(e){ c+=e.message } } out.push(c, t.last); }
        \\{ const o={ n:0, set s(a){ this.n+=a } }; for(let i=0;i<100;i++) o.s=i; out.push(o.n); }
        \\{ const proto={ set z(a){ this.got=a } }; const lone=Object.create(proto); lone.own=1; for(let i=0;i<50;i++) lone.z=i;
        \\  Object.defineProperty(proto,'z',{ value:5, writable:true, configurable:true }); lone.z=77; out.push(lone.got, lone.z, proto.z);
        \\  const other=Object.create(proto); other.z=1; out.push(Object.keys(other).join()); }
        \\{ class D{ set d(a){ this.count=(this.count||0)+1 } } const d=new D(); for(let i=0;i<10;i++) d.d=i; delete D.prototype.d; d.d=5; out.push(d.count, d.d); }
        \\{ 'use strict'; class RO{ get r(){ return 1 } } const r=new RO(); let m='none'; try { (function(){ 'use strict'; r.r=2 })() } catch(e){ m=e.constructor.name } out.push(m); }
        \\{ class G{ set g(a){ this.a=[a,new Array(20).fill(a)] } } const g=new G(); let s=0; for(let i=0;i<3000;i++){ g.g=i; s+=g.a[1][19] } out.push(s); }
        \\print(out.join('|'));
    ,
        \\2000|0,0,1,10,2,20,3,30,4,40|7|t3|5|4950|49|77|5|z|10|5|TypeError|4498500
        \\
    );
}

test "a for-of over a generator skips the protocol lookups only while the prototype chain is untouched" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\function* g(a){ yield a; yield a+1 }
        \\{ let s=0; for(const x of g(1)) s+=x; out.push(s); }
        \\// own next on the generator object
        \\{ const it=g(5); it.next=function(){ return { done:true } }; let s=0; for(const x of it) s+=x; out.push(s); }
        \\// own Symbol.iterator on the generator object
        \\{ const it=g(5); it[Symbol.iterator]=function(){ return [7,8][Symbol.iterator]() }; let s=0; for(const x of it) s+=x; out.push(s); }
        \\// function prototype with its own next / Symbol.iterator
        \\function* h(a){ yield a }
        \\h.prototype.next=function(){ return { done:true } };
        \\{ let s=0; for(const x of h(3)) s+=x; out.push(s); }
        \\function* k(a){ yield a }
        \\k.prototype[Symbol.iterator]=function(){ return [40][Symbol.iterator]() };
        \\{ let s=0; for(const x of k(3)) s+=x; out.push(s); }
        \\// replaced function prototype
        \\function* m(a){ yield a }
        \\m.prototype={ next(){ return { done:false, value:9, } }, [Symbol.iterator](){ let n=0; return { next(){ return n++<2?{done:false,value:n}:{done:true} } } } };
        \\{ let s=0; for(const x of m(3)) s+=x; out.push(s); }
        \\function* nul(a){ yield a }
        \\nul.prototype=null;
        \\{ let s=0; for(const x of nul(4)) s+=x; out.push(s); }
        \\// getter on a user prototype
        \\function* acc(a){ yield a }
        \\Object.defineProperty(acc.prototype,'next',{ get(){ out.push('get'); return function(){ return { done:true } } } });
        \\{ let s=0; for(const x of acc(4)) s+=x; out.push(s); }
        \\// patched intrinsics, then restored
        \\const GP=Object.getPrototypeOf(g.prototype), IP=Object.getPrototypeOf(GP);
        \\const origNext=GP.next;
        \\GP.next=function(){ const r=origNext.call(this); if(!r.done) r.value*=10; return r };
        \\{ let s=0; for(const x of g(1)) s+=x; out.push(s); }
        \\GP.next=origNext;
        \\{ let s=0; for(const x of g(1)) s+=x; out.push(s); }
        \\const origIter=IP[Symbol.iterator];
        \\IP[Symbol.iterator]=function(){ return [100][Symbol.iterator]() };
        \\{ let s=0; for(const x of g(1)) s+=x; out.push(s); }
        \\IP[Symbol.iterator]=origIter;
        \\GP[Symbol.iterator]=function(){ return [200][Symbol.iterator]() };
        \\{ let s=0; for(const x of g(1)) s+=x; out.push(s); }
        \\delete GP[Symbol.iterator];
        \\{ let s=0; for(const x of g(1)) s+=x; out.push(s); }
        \\// break closes the generator
        \\function* fin(){ try { yield 1; yield 2 } finally { out.push('closed') } }
        \\{ for(const x of fin()) break; }
        \\// spread and destructuring are unaffected
        \\out.push([...g(2)].join(), (([a,b])=>a+b)(g(3)));
        \\print(out.join('|'));
    ,
        \\3|0|15|0|40|3|4|get|0|30|3|100|200|3|closed|2,3|7
        \\
    );
}

test "a generator whose prologue only binds this is parked without running it" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\class D { constructor(){ this.items=[1,2,3]; } *each(){ for (const x of this.items) yield x*2; } *viaArrow(){ const f=()=>this.items.length; yield f(); yield this; } static *s(){ yield typeof this; } }
        \\const d=new D(); out.push([...d.each()].join(), [...d.viaArrow()][0], [...d.viaArrow()][1]===d, [...D.s()][0]);
        \\function* sloppy(){ yield this===globalThis; yield typeof this; }
        \\out.push([...sloppy()].join(), [...sloppy.call(5)].join(), [...sloppy.call(null)].join());
        \\function* strict(){ 'use strict'; yield this; yield typeof this; }
        \\out.push([...strict()].join(), [...strict.call(5)].join(), [...strict.call("s")].join());
        \\const o={ *g(a,b=a+1){ yield this.k+a+b }, k:10 }; out.push([...o.g(1)].join());
        \\{ let s=0; for (let i=0;i<3000;i++) for (const x of d.each()) s+=x; out.push(s); }
        \\{ const g=d.each(); out.push(JSON.stringify(g.next()), JSON.stringify(g.return(7)), JSON.stringify(g.next())); }
        \\{ const g=d.each(); let m='no'; try { g.throw(new Error('x')) } catch(e){ m=e.message } out.push(m, JSON.stringify(g.next())); }
        \\print(out.join('|'));
    ,
        \\2,4,6|3|true|function|true,object|false,object|true,object|,undefined|5,number|s,string|13|36000|{"value":2,"done":false}|{"value":7,"done":true}|{"done":true}|x|{"done":true}
        \\
    );
}

test "a leaf called with surplus arguments takes its exact frame and never sees them" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\const one=x=>x*2, two=(a,b)=>a+b; let cap=5; const useCap=x=>x+cap;
        \\function named(a){ return a+1 } function withArgs(a){ return arguments.length } function rest(a,...r){ return r.length } function dflt(a,b=7){ return a+b }
        \\const o={ m(a){ return a+this.k }, k:3 };
        \\let s=0; for(let i=0;i<500;i++){ s+=one(i,i+1)+two(i,2,3,4)+useCap(i,9,9)+named(i,0)+withArgs(i,1,2)+rest(i,1,2,3)+dflt(i,1,5)+o.m(i,7,8)+one(i,1,2,3,4,5,6) }
        \\out.push(s);
        \\function side(){ out.push('e'); return 1 } out.push(one(3, side(), side()));
        \\function thr(a){ if(a>2) throw new Error('t'); return a } try { thr(5,1,2) } catch(e){ out.push(e.message) }
        \\function gcy(a){ return [a,new Array(10).fill(a)] } { let t=0; for(let i=0;i<3000;i++) t+=gcy(i,{x:i},[i])[1][9]; out.push(t); }
        \\function deep(n){ return n===0?0:1+deep(n-1, n, n) } out.push(deep(200,1,2));
        \\out.push([1,2,3].map(x=>x*2).join(), [1,2,3].filter((x)=>x>1).join(), [1,2,3].reduce((a,x)=>a+x,0));
        \\print(out.join('|'));
    ,
        \\1131750|e|e|6|t|4498500|200|2,4,6|2,3|6
        \\
    );
}

test "a store through a Proxy with no set, defineProperty or getOwnPropertyDescriptor trap is the target's plain store" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\{ const t={}; const p=new Proxy(t,{}); p.a=1; p.a=2; out.push(t.a, Object.keys(t).join()); }
        \\{ const t={}; const log=[]; const p=new Proxy(t,{ defineProperty(o,k,d){ log.push('def:'+String(k)); return Reflect.defineProperty(o,k,d) } }); p.a=1; out.push(log.join(), t.a); }
        \\{ const t={}; const log=[]; const p=new Proxy(t,{ getOwnPropertyDescriptor(o,k){ log.push('gopd:'+String(k)); return Reflect.getOwnPropertyDescriptor(o,k) } }); p.a=1; p.a=2; out.push(log.join(), t.a); }
        \\{ const proto={ set s(v){ this.got=v } }; const t=Object.create(proto); const p=new Proxy(t,{}); p.s=5; out.push(t.got, Object.keys(t).join(), p.got); }
        \\{ const t=Object.freeze({a:1}); const p=new Proxy(t,{}); p.a=2; p.b=3; out.push(t.a, t.b); let m='ok'; try { (function(){ 'use strict'; p.b=3 })() } catch(e){ m=e.constructor.name } out.push(m); }
        \\{ const t={}; Object.defineProperty(t,'r',{ value:1, writable:false }); const p=new Proxy(t,{}); p.r=9; out.push(t.r); }
        \\{ const t=[]; const p=new Proxy(t,{}); p[0]=1; p.length=5; out.push(t.length, t[0]); }
        \\{ const t={}; const p=new Proxy(t,{}); const child=Object.create(p); child.x=1; out.push(Object.keys(t).length, Object.keys(child).join()); }
        \\{ const t={}; const p=new Proxy(t,{}); const q=new Proxy(p,{}); q.z=7; out.push(t.z); }
        \\{ const h={}; const t={}; const p=new Proxy(t,h); p.a=1; h.set=function(o,k,v){ o[k]=v*10; return true }; p.b=2; delete h.set; Object.setPrototypeOf(h,{ defineProperty(o,k,d){ d.value=99; return Reflect.defineProperty(o,k,d) } }); p.c=3; out.push(t.a,t.b,t.c); }
        \\{ const t={}; const p=new Proxy(t,{}); let s=0; for(let i=0;i<2000;i++){ p['k'+(i%7)]=i; delete p['k'+(i%7)]; p.keep=i } out.push(t.keep, Object.keys(t).join()); }
        \\{ const { proxy, revoke }=Proxy.revocable({}, {}); revoke(); let m='none'; try { proxy.a=1 } catch(e){ m=e.constructor.name } out.push(m); }
        \\print(out.join('|'));
    ,
        \\2|a|def:a|1|gopd:a,gopd:a|2|5|got|5|1||TypeError|1|5|1|0|x|7|1|20|99|1999|keep|TypeError
        \\
    );
}

test "a Proxy trap entered from get, set and in returns through its own tail: settled results, invariant checks, falsy and missing results, throws, cells, collection and nesting" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\function run(f){ try { out.push(String(f())) } catch(e){ out.push(e.constructor.name) } }
        \\const frozen=Object.freeze({a:1}); const plain={a:1,b:2};
        \\// get: settled in the return tail, undefined result, invariant violation, throw
        \\run(()=>{ const p=new Proxy(plain,{get(t,k,r){ return t[k]+1 }}); let s=0; for(let i=0;i<50;i++) s+=p.a; return s });
        \\run(()=>{ const p=new Proxy(plain,{get(t,k,r){}}); let s=''; for(let i=0;i<3;i++) s+=p.a; return s });
        \\run(()=>{ const p=new Proxy(frozen,{get(t,k,r){ return 1 }}); return p.a });
        \\run(()=>{ const p=new Proxy(frozen,{get(t,k,r){ return 2 }}); return p.a });
        \\run(()=>{ const p=new Proxy(plain,{get(t,k,r){ throw new RangeError('x') }}); return p.a });
        \\run(()=>{ const p=new Proxy(plain,{get(t,k){ return k }}); return p.zz });
        \\run(()=>{ const p=new Proxy(plain,{get(t,k,r,extra){ return extra===undefined && r===p }}); return p.a });
        \\// has: true settles in the tail, false is checked against the target
        \\run(()=>{ const p=new Proxy(plain,{has(t,k){ return true }}); let n=0; for(let i=0;i<20;i++) if('q' in p) n++; return n });
        \\run(()=>{ const p=new Proxy(plain,{has(t,k){ return false }}); return 'a' in p });
        \\run(()=>{ const p=new Proxy(frozen,{has(t,k){ return false }}); return 'a' in p });
        \\run(()=>{ const p=new Proxy(plain,{has(t,k){ return 1 }}); return 'q' in p });
        \\run(()=>{ const p=new Proxy(plain,{has(t,k){}}); return 'q' in p });
        \\// set: true over an unconstrained property, false (sloppy and strict), frozen target
        \\run(()=>{ const t={a:0}; const p=new Proxy(t,{set(t,k,v,r){ t[k]=v*2; return true }}); for(let i=0;i<10;i++) p.a=i; return t.a });
        \\run(()=>{ const t={a:0}; const p=new Proxy(t,{set(t,k,v,r){ return false }}); p.a=1; return t.a });
        \\run(()=>{ 'use strict'; const t={a:0}; const p=new Proxy(t,{set(t,k,v,r){ return false }}); p.a=1; return t.a });
        \\run(()=>{ const p=new Proxy(frozen,{set(t,k,v,r){ return true }}); p.a=2; return 'set' });
        \\run(()=>{ const p=new Proxy(frozen,{set(t,k,v,r){ return true }}); p.a=1; return 'same' });
        \\run(()=>{ const t={a:0}; const p=new Proxy(t,{set(t,k,v,r){ return 'yes' }}); p.a=1; return t.a });
        \\run(()=>{ const t={a:0}; const p=new Proxy(t,{set(t,k,v,r){}}); p.a=1; return t.a });
        \\// a trap that closes over a cell and one that allocates enough to collect
        \\run(()=>{ let hits=0; const p=new Proxy(plain,{get(t,k,r){ const f=()=>hits++; f(); return t[k] }}); let s=0; for(let i=0;i<30;i++) s+=p.b; return s+':'+hits });
        \\run(()=>{ const p=new Proxy(plain,{get(t,k,r){ const junk=[]; for(let i=0;i<2000;i++) junk.push({i}); return junk.length+t[k] }}); let s=0; for(let i=0;i<40;i++) s+=p.a; return s });
        \\// nested proxies and a trap reached through a prototype chain
        \\run(()=>{ const inner=new Proxy(plain,{get(t,k,r){ return t[k]*10 }}); const outer=new Proxy(inner,{get(t,k,r){ return t[k]+1 }}); return outer.a+','+outer.b });
        \\run(()=>{ const o=Object.create(new Proxy(plain,{get(t,k,r){ return r===o?'recv':'other' }, has(t,k){ return k==='viaProto' }})); return o.a+','+('viaProto' in o) });
        \\print(out.join('|'));
    ,
        \\100|undefinedundefinedundefined|1|TypeError|RangeError|zz|true|20|false|TypeError|true|false|18|0|TypeError|TypeError|same|0|0|60:30|80040|11,21|recv,true
        \\
    );
}

test "BigInt results past the short range: unary steps and negation, branch truthiness, one-limb products, asUintN and asIntN wraps agree with the spec values" {
    try helpers.expectPrintsFresh(
        \\function hash(o){ let h=0; const str=o.join(','); for (let i=0;i<str.length;i++) h=(h*31+str.charCodeAt(i))|0; return o.length+' '+h; }
        \\const vals=[0n,1n,-1n,5n,-5n,140737488355327n,140737488355328n,-140737488355328n,-140737488355329n,9223372036854775807n,9223372036854775808n,-9223372036854775808n,12345678901234567890n,-12345678901234567890n,18446744073709551615n,18446744073709551616n,-18446744073709551616n,2n**127n,-(2n**127n),2n**128n-1n,2n**200n+12345n,-(2n**200n+12345n),2n**256n-1n,2n**300n+7n];
        \\const o=[];
        \\for (const v of vals){ let a=v; o.push(String(-v)); a++; o.push(String(a)); a=v; a--; o.push(String(a)); o.push(String(~v)); o.push(v?1:0, !v?1:0);
        \\  for (const b of [0,1,7,47,48,63,64,65,127,128,129,200,255,256,257,400]) o.push(String(BigInt.asUintN(b,v)), String(BigInt.asIntN(b,v))); }
        \\const m=[]; const f=[12345678901234567890n,-12345678901234567890n,3n,-3n,0n,281474976710655n,140737488355328n,18446744073709551615n,4294967296n,-1n,1n];
        \\for (const x of f) for (const y of f) m.push(String(x*y));
        \\let t=0; for (let i=0;i<300;i++){ const q=(12345678901234567890n>>BigInt(i%70))&1n; if (q) t++; if (!(q-1n)) t+=2; }
        \\print(hash(o)+'|'+hash(m)+'|'+t+'|'+String(BigInt.asUintN(64,-1n))+'|'+String(BigInt.asIntN(64,2n**63n)));
    ,
        \\912 -2073439306|121 931652937|414|18446744073709551615|-9223372036854775808
        \\
    );
}

test "a call with fewer arguments than parameters pads its frame: defaults, strict this, arguments, closures, methods, a throwing default, recursion and collection" {
    try helpers.expectPrintsFresh(
        \\const out=[];
        \\function d(a, b = 7){ return a + b; }
        \\function u(a, b){ return b === undefined ? a : a + b; }
        \\function three(a, b, c){ return [a, b, c].map(String).join('/'); }
        \\function strict(a, b){ 'use strict'; return (this === undefined) + ':' + a + ':' + b; }
        \\function args(a, b){ return arguments.length + ':' + a + ':' + b; }
        \\function clos(a, b){ return () => a + '|' + b; }
        \\function dflt(a, b = a * 2, c = b + 1){ return a + ',' + b + ',' + c; }
        \\function thrower(a, b = (() => { throw new RangeError('d') })()){ return a; }
        \\class K { m(a, b = 5){ return a + b; } s(a, b){ return b === undefined ? 'u' + a : a + b; } get g(){ return this.m(1); } static t(a, b, c){ return String(c) + a; } }
        \\const k = new K();
        \\let s = 0; for (let i = 0; i < 300; i++) s += d(i) + u(i) + k.m(i) + (k.s(i) === 'u' + i ? 1 : 0);
        \\out.push(s, three(1), three(1, 2), three(), strict(1), args(1), args(), clos(1)(), dflt(3), dflt(3, 1), k.g, K.t(1));
        \\try { thrower(1) } catch (e) { out.push(e.constructor.name) }
        \\function rec(n, acc){ return n === 0 ? (acc === undefined ? 'u' : acc) : rec(n - 1); }
        \\out.push(rec(50));
        \\function junk(a, b){ const j = []; for (let i = 0; i < 3000; i++) j.push({ i }); return j.length + (b === undefined ? a : 0); }
        \\let g = 0; for (let i = 0; i < 30; i++) g += junk(i); out.push(g);
        \\print(out.join('|'));
    ,
        \\138450|1/undefined/undefined|1/2/undefined|undefined/undefined/undefined|true:1:undefined|1:1:undefined|0:undefined:undefined|1|undefined|3,6,7|3,1,2|6|undefined1|RangeError|u|90435
        \\
    );
}
