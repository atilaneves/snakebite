module snakebite.backends.interpreter.preparedfacts;

private:

import snakebite.frontend.ast: CallExp, CastExp, Expression, FuncDeclaration,
    Loc, StringExp, StructLiteralExp, Terror, Tfunction, Ttuple, Type,
    VarDeclaration;
import snakebite.frontend.typefacts: baseType;
import snakebite.language.statics.typeinfo: RuntimeTypes;
import snakebite.language.storage.lifetime: AggregateInitPlan, planStructLiteral;
import snakebite.language.operators.casts: CastPlan, classify;
import snakebite.language.context.source: ContextSource, calleeContextSourceOf;
import snakebite.frontend.compiler: gagged, inFrontend;
import snakebite.frontend.typefacts: typeFacts, tryTypeFacts, bitfieldAccess;
import snakebite.native.value: TypeFacts;
import snakebite.language.statics.data: NativeData;
import snakebite.native.value: BitfieldAccess;
import snakebite.native.signature: SignatureTable;
import snakebite.ffi.callplanstore: CallPlanStore;
import snakebite.host.sharedtable: SharedTable;

// Facts have one program owner. Preparation and ordinary execution use the
// same builders, so a prepared callback reads the same immutable entries.
package struct PreparedFacts {
    private SharedTable!(Type, TypeFacts) _types;
    private SharedTable!(VarDeclaration, BitfieldAccess) _bitfields;
    private SharedTable!(StructLiteralExp, AggregateInitPlan) _literals;
    private SharedTable!(CastExp, CastPlan) _casts;
    private SharedTable!(Expression, bool) _temporaryEnds;
    private struct ContextKey {
        const(void)* site;
        const(void)* callee;
    }
    private SharedTable!(ContextKey, ContextSource) _contexts;

    private NativeData* _nativeData;
    private RuntimeTypes* _runtimeTypes;
    private SignatureTable* _signatures;
    private CallPlanStore* _plans;

    package this(
        NativeData* nativeData, RuntimeTypes* runtimeTypes,
        SignatureTable* signatures, CallPlanStore* plans,
    ) {
        _nativeData = nativeData;
        _runtimeTypes = runtimeTypes;
        _signatures = signatures;
        _plans = plans;
    }

    package TypeFacts typeOf(Type type) {
        if (auto found = type in _types)
            return *found;
        return *_types.insert(type, typeFacts(type));
    }

    package void prepareType(Type type) {
        attempt({
            prepareValue(type);
            if (type !is null) {
                auto base = type.baseType;
                if (base !is type)
                    prepareValue(base);
            }
        });
    }

    private void prepareValue(Type type) {
        if (type is null || type in _types)
            return;
        const kind = type.baseType.ty;
        if (kind == Tfunction || kind == Ttuple || kind == Terror)
            return;
        TypeFacts facts;
        if (tryTypeFacts(type, facts))
            _types.insert(type, facts);
    }

    package void prepareBitfield(VarDeclaration field) {
        attempt({ bitfieldOf(field); });
    }

    package void prepareZeroInitialized(Type type) {
        attempt({
            auto element = inFrontend!"baseElemOf"(type);
            if (element.isTypeStruct !is null)
                prepareDefault(element);
        });
    }

    // Cold nodes that never execute must not force large default storage.
    private enum preparedBytesLimit = 64 * 1024;

    private void prepareDefault(Type type) {
        TypeFacts facts;
        if (tryTypeFacts(type, facts) && facts.size <= preparedBytesLimit)
            _nativeData.initialValue(type, Loc.initial);
    }

    package void prepareStorage(VarDeclaration variable) {
        TypeFacts facts;
        if (!tryTypeFacts(variable.type, facts)
                || facts.size > preparedBytesLimit)
            return;
        if (variable.isThreadlocal)
            _nativeData.tlsDescriptorOf(variable);
        else
            _nativeData.storageOf(variable);
    }

    package void prepareLiteral(StructLiteralExp expression) {
        attempt({
            structLiteralOf(expression);
            if (expression.useStaticInit)
                prepareDefault(expression.type);
        });
    }

    package void prepareString(StringExp expression) {
        attempt({ _nativeData.stringData(expression); });
    }

    package void prepareCast(CastExp expression) {
        import snakebite.frontend.ast: Tvoid;

        if (expression.type is null || expression.type.baseType.ty == Tvoid)
            return;
        attempt({ castOf(expression); });
    }

    // The type information of a `typeid` is made ready to run when its
    // function is prepared: the first use can be in a finalizer, where the
    // GC forbids the allocation that a question to the process makes.
    package void prepareTypeInfo(Type type) {
        attempt({ _plans.ready(_runtimeTypes.get(type)); });
    }

    package void prepareTemporaryEnds(
        FuncDeclaration function_,
        Expression root,
    ) {
        attempt({ endsTemporaries(function_, root); });
    }

    // See `snakebite.language.control.unwinding.endsTemporaries`.
    package bool endsTemporaries(FuncDeclaration function_, Expression root) {
        import snakebite.language.control.unwinding:
            sharedEndsTemporaries = endsTemporaries;

        if (auto found = root in _temporaryEnds)
            return *found;
        return *_temporaryEnds.insert(
            root, sharedEndsTemporaries(function_, root));
    }

    // Failed eager analysis must stay for the execution that needs the node.
    private static void attempt(scope void delegate() action) {
        try
            gagged(action);
        catch (Exception) {
        }
    }

    package const(BitfieldAccess)* bitfieldOf(VarDeclaration field) {
        if (auto found = field in _bitfields)
            return found;
        return _bitfields.insert(field, bitfieldAccess(field));
    }

    package AggregateInitPlan* structLiteralOf(StructLiteralExp expression) {
        if (auto found = expression in _literals)
            return found;
        return _literals.insert(expression, planStructLiteral(expression));
    }

    package const(CastPlan)* castOf(CastExp expression) {
        if (auto found = expression in _casts)
            return found;
        // `.im` keeps the type of dmd's `castTo` in `.to`, then overwrites
        // `.type` with the matching real type. Use `.to` to retain that cast.
        auto destType = expression.to !is null
            ? expression.to : expression.type;
        return _casts.insert(expression, classify(expression.e1, destType));
    }

    package const(ContextSource)* contextOf(
        CallExp site, FuncDeclaration caller, FuncDeclaration callee,
    ) {
        const key = ContextKey(cast(const(void)*) site, cast(const(void)*) callee);
        if (auto found = key in _contexts)
            return found;
        // Inherited contracts can need a base frame even if its body never
        // runs. Callback preparation must build that context before entry.
        return _contexts.insert(key,
            calleeContextSourceOf(caller, callee, *_signatures));
    }
}
