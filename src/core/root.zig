//! Internal aggregation root for the engine's dependency-low core layer.
//!
//! This file re-exports core identities and embedding option types without
//! adding ownership: lifetime contracts remain with their defining modules.
//! It is the sanctioned import surface for exec/runtime/binding and the public
//! facade. Fixed execution operations cross the explicit engine_services.zig
//! boundary; core and exec are not independently compiled backends. Host policy,
//! event loops, binding, parser and CLI logic remain outside core. QuickJS has
//! no matching translation unit; this is zjs's layer boundary.

pub const subsystem_name = "core_runtime";

pub const value = @import("value.zig");
pub const value_semantics = @import("value_semantics.zig");
pub const value_format = @import("value_format.zig");
pub const value_string = @import("value_string.zig");
pub const number = @import("number.zig");
pub const gc = @import("gc.zig");
pub const reinterpret = @import("reinterpret.zig").reinterpret;
pub const gc_roots = @import("gc_roots.zig");
pub const atom = @import("atom.zig");
pub const string = @import("string.zig");
pub const bigint = @import("bigint.zig");
pub const class = @import("class.zig");
pub const shape = @import("shape.zig");
pub const global_slots = @import("global_slots.zig");
pub const function = @import("function.zig");
pub const function_bytecode = @import("../bytecode.zig").function_bytecode;
pub const module = @import("module.zig");
pub const property = @import("property.zig");
pub const promise = @import("promise.zig");
pub const jobs = @import("jobs.zig");
pub const json = @import("json.zig");
pub const regexp = @import("regexp.zig");
pub const uri = @import("uri.zig");
pub const symbol = @import("symbol.zig");
pub const host_function = @import("host_function.zig");
pub const native_entry = @import("native_entry.zig");
pub const NativeEntry = native_entry.NativeEntry;
pub const LeafSig = native_entry.LeafSig;
pub const native_object = @import("native_object.zig");
pub const NativeType = native_object.NativeType;
pub const descriptor = @import("descriptor.zig");
pub const object = @import("object.zig");
pub const var_ref = @import("var_ref.zig");
pub const array = @import("array.zig");
pub const collection = @import("collection.zig");
pub const typed_array = @import("typed_array.zig");
pub const typed_array_names = @import("typed_array_names.zig");
pub const error_names = @import("error_names.zig");
pub const errors = @import("errors.zig");
pub const runtime = @import("../runtime.zig");
pub const context = @import("context.zig");
pub const exception = @import("exception.zig");
pub const execution = @import("execution.zig");
pub const profile = @import("profile.zig");
pub const gc_address_registry = @import("gc_address_registry.zig");
/// Measured size-class table and publication histogram.
pub const gc_space = @import("gc_space.zig");
pub const gc_nursery = @import("gc_nursery.zig");
pub const gc_storage = @import("gc_storage.zig");
pub const local = @import("local.zig");
pub const Local = local.Local;
pub const gc_block_heap = @import("gc_block_heap.zig");
pub const gc_carrier = @import("gc_carrier.zig");
pub const gc_visit = @import("gc_visit.zig");
pub const generator_state = @import("generator_state.zig");
pub const gc_trace_stw = @import("gc_trace_stw.zig");
pub const gc_driver = @import("gc_driver.zig");
pub const property_state = @import("property_state.zig");
pub const gc_weak = @import("gc_weak.zig");
pub const gc_conservative = @import("gc_conservative.zig");
pub const thread_stack = @import("thread_stack.zig");
pub const vm_stack = @import("vm_stack.zig");
pub const interrupt = @import("interrupt.zig");

pub const JSValue = value.JSValue;
pub const JSString = JSValue.String;
pub const JSBytes = JSValue.Bytes;
pub const Tag = value.Tag;
pub const Atom = atom.Atom;
pub const AtomTable = atom.AtomTable;
pub const ClassId = class.ClassId;
pub const Shape = shape.Shape;
pub const FunctionBytecode = function_bytecode.FunctionBytecode;
pub const ModuleRecord = module.ModuleRecord;
pub const Object = object.Object;
pub const ObjectFlags = object.ObjectFlags;
pub const VarRef = var_ref.VarRef;
pub const Descriptor = descriptor.Descriptor;
pub const JSRuntime = runtime.JSRuntime;
pub const VmStackArena = runtime.VmStackArena;
pub const JSContext = context.JSContext;
pub const RealmContext = context.RealmContext;
pub const RealmRef = context.RealmRef;
pub const JSValueHandle = runtime.JSValueHandle;
pub const LocalHandle = runtime.LocalHandle;
pub const HandleScope = runtime.HandleScope;
pub const WeakPersistentCallback = runtime.WeakPersistentCallback;
pub const WeakPersistentValue = runtime.WeakPersistentValue;
pub const NativePin = runtime.NativePin;
pub const RuntimeMemoryUsage = runtime.MemoryUsage;
pub const DynamicImportLoader = runtime.DynamicImportLoader;
pub const DynamicImportLoaderScope = runtime.DynamicImportLoaderScope;
pub const DynamicImportCallback = context.DynamicImportCallback;
pub const ContextOptions = context.ContextOptions;
pub const GCPolicy = gc.Policy;
pub const GCStats = gc.Stats;
pub const GCDetailedStats = gc.DetailedStats;
pub const GCPauseDistribution = gc.PauseDistribution;
pub const EvalMode = context.EvalMode;
pub const EvalOptions = context.ContextEvalOptions;
pub const EvalTiming = context.ContextEvalTiming;
pub const DataPropertyOptions = context.DataPropertyOptions;
pub const PropertyAccessOptions = context.PropertyAccessOptions;
pub const PropertyDescriptor = context.PropertyDescriptor;
pub const FunctionCallOptions = context.FunctionCallOptions;
pub const ErrorOptions = context.ErrorOptions;
pub const ScriptEvalOptions = context.ScriptEvalOptions;
pub const SharedArrayBufferRef = context.SharedArrayBufferRef;
pub const BacktraceFrame = context.BacktraceFrame;
pub const ActiveBacktraceFrame = context.ActiveBacktraceFrame;
pub const ActiveBacktraceSnapshot = context.ActiveBacktraceSnapshot;
pub const BacktraceLocation = context.BacktraceLocation;
pub const BacktraceLocationResolver = context.BacktraceLocationResolver;
pub const OpcodeProfile = profile.OpcodeProfile;
