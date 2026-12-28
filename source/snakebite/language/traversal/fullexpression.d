module snakebite.language.traversal.fullexpression;


private:

import snakebite.language.traversal.expressionend: FullExpressionEnd;

public import snakebite.language.traversal.expressionend: FullExpressionKind;


// The shared policy for entering a full expression. A nested evaluation
// keeps the outer root and lifetime, so a declaration reached through a
// comma expression cannot start a second lifetime.
public struct FullExpressionScope {
    public alias Position = FullExpressionEnd.Position;
    public alias kindOf = FullExpressionEnd.kindOf;
    public alias endsWithin = FullExpressionEnd.endsWithin;

    // Whether a backend reads `result` after the destructors of the full
    // expression at `position`. The answer is false inside the destructors
    // that end a full expression, and for a position that is part of the
    // active one.
    public bool readsResultAfterEnd(
        in Position position,
        imported!"snakebite.frontend.ast".Expression result,
    ) const {
        return opens(position) && !_ending
            && readsLvalueAfterEnd(position, result);
    }

    // Whether a full expression at `position` with the value `result` reads
    // its result after its destructors ran, when it opens a full expression
    // of its own.
    public static bool readsLvalueAfterEnd(
        in Position position,
        imported!"snakebite.frontend.ast".Expression result,
    ) {
        // Most results are no lvalue, and then nothing looks for destructors.
        const isLvalue = kindOf(position) == FullExpressionKind.value
            && isLvalueResult(result);
        const facts = FullExpressionEnd.Result(
            isLvalue,
            isLvalue && hasOperandDestructors(result),
        );
        return FullExpressionEnd.readsResultAfter(position, facts);
    }

    // `appendDtors` leaves the result unchanged when `varsInScope` has no
    // destructor. Inner `toElemDtor` operands consume their own entries;
    // declarations in a called function do not belong to this expression.
    public static bool hasOperandDestructors(
        imported!"snakebite.frontend.ast".Expression result,
    ) {
        import snakebite.frontend.ast: AssertExp, DeclarationExp, FuncExp,
            LogicalExp, SemanticTimeTransitiveVisitor, STC, ThrowExp;
        import snakebite.language.layout.lowered: LoweredExpressionTypes;

        extern(C++) static final class Finder: SemanticTimeTransitiveVisitor {
            alias visit = SemanticTimeTransitiveVisitor.visit;
            bool found;

            override void visit(DeclarationExp expression) {
                auto variable = expression.declaration.isVarDeclaration;
                if (variable is null || variable.isStatic
                        || (variable.storage_class
                            & (STC.manifest | STC.extern_ | STC.tls
                                | STC.gshared)))
                    return;
                if (variable.needsScopeDtor)
                    found = true;
                if (!found && variable._init !is null) {
                    auto initializer = variable._init.isExpInitializer;
                    if (initializer !is null)
                        initializer.exp.accept(this);
                }
            }

            override void visit(LogicalExp expression) {
                expression.e1.accept(this);
            }

            override void visit(AssertExp expression) {
                expression.e1.accept(this);
            }

            override void visit(ThrowExp) {}
            override void visit(FuncExp) {}

            static foreach (E; LoweredExpressionTypes) {
                override void visit(E expression) {
                    if (expression.lowering !is null)
                        expression.lowering.accept(this);
                    else
                        super.visit(expression);
                }
            }
        }

        scope finder = new Finder;
        result.accept(finder);
        return finder.found;
    }

    // The expression whose address a backend resolves for a result that
    // `readsResultAfterEnd`: dmd's glue code does not copy the value for a
    // cast that keeps the representation, such as `string` to
    // `const(char)[]`.
    public static imported!"snakebite.frontend.ast".Expression lvalueOf(
        imported!"snakebite.frontend.ast".Expression result,
    ) {
        import snakebite.language.operators.casts: classify;
        import snakebite.native.value: CastKind;
        import snakebite.frontend.typefacts: baseType;

        while (auto cast_ = result.isCastExp) {
            if (cast_.lowering !is null)
                break;
            if (!cast_.e1.type.baseType.equals(cast_.to.baseType)) {
                const plan = classify(cast_.e1.type, cast_.type);
                if (plan.kind != CastKind.copy
                        && !(plan.kind == CastKind.classReference
                            && plan.referenceOffset == 0))
                    break;
            }
            result = cast_.e1;
        }
        return result;
    }

    public struct CallState {
        private const(void)* root;
        private FullExpressionKind kind;
        private size_t depth;
        private bool ending;
    }

    private const(void)* _root;
    private FullExpressionKind _kind;
    private size_t _depth;
    private bool _ending;

    public void run(
        in Position position,
        const(void)* root,
        scope void delegate() begin,
        scope void delegate() evaluate,
        scope void delegate() end,
    ) {
        if (!endsWithin(position))
            return run(kindOf(position), root, begin, evaluate, end);

        const state = suspendCall;
        scope (exit) resumeCall(state);
        run(kindOf(position), root, begin, evaluate, end);
    }

    private void run(
        in FullExpressionKind kind,
        const(void)* root,
        scope void delegate() begin,
        scope void delegate() evaluate,
        scope void delegate() end,
    ) {
        const outer = _depth == 0;
        if (outer) {
            _kind = kind;
            _root = root;
        }
        ++_depth;
        scope (exit) {
            --_depth;
            if (_depth == 0)
                _root = null;
        }
        if (outer)
            begin();
        scope (exit)
            if (outer)
                runEnd(end);
        evaluate();
    }

    // Runs `end`, which ends the values of the expression. `evaluate` can do
    // it for an exception before the exception leaves it.
    public void runEnd(scope void delegate() end) {
        _ending = true;
        scope (exit) _ending = false;
        end();
    }

    public CallState suspendCall() {
        const state = CallState(_root, _kind, _depth, _ending);
        _root = null;
        _depth = 0;
        _ending = false;
        return state;
    }

    public void resumeCall(CallState state) {
        _root = state.root;
        _kind = state.kind;
        _depth = state.depth;
        _ending = state.ending;
    }

    // Whether running a full expression at the position starts a new one,
    // as opposed to being part of the one that is active.
    public bool opens(in Position position) const @safe @nogc nothrow pure {
        return endsWithin(position) || !active;
    }

    public bool active() const @safe @nogc nothrow pure {
        return _depth != 0;
    }

    public const(void)* root() const @safe @nogc nothrow pure {
        return _root;
    }

    public bool rootOwnsTemporary() const {
        return _kind == FullExpressionKind.value;
    }

}

// Whether dmd's glue code turns `result` into a memory reference: see
// `FullExpressionEnd.isLvalue`. dmd folds `__ctfe` to a constant.
private bool isLvalueResult(
    imported!"snakebite.frontend.ast".Expression result,
) {
    result = FullExpressionScope.lvalueOf(result);
    if (auto comma = result.isCommaExp)
        return isLvalueResult(comma.e2);
    if (auto conditional = result.isCondExp)
        return FullExpressionEnd.isLvalueOfArms(
            isLvalueResult(conditional.e1),
            isLvalueResult(conditional.e2),
        );
    return FullExpressionEnd.isLvalue(operandOf(result));
}

private FullExpressionEnd.Operand operandOf(
    imported!"snakebite.frontend.ast".Expression result,
) {
    if (auto variable = result.isVarExp) {
        import snakebite.frontend.dmd.delegates: isCtfeVariable;

        auto declaration = variable.var.isVarDeclaration;
        const isStorage =
            declaration !is null && !isCtfeVariable(declaration);
        return FullExpressionEnd.Operand(
            isStorage: isStorage,
            isThreadLocal: isStorage && declaration.isThreadlocal,
        );
    }

    if (auto field = result.isDotVarExp) {
        auto variable = field.var.isVarDeclaration;
        return FullExpressionEnd.Operand(
            isStorage: variable !is null
                && variable.isBitFieldDeclaration is null,
        );
    }

    if (auto pointer = result.isPtrExp)
        return FullExpressionEnd.Operand(
            isStorage: true,
            isOfCall: FullExpressionScope
                .lvalueOf(pointer.e1).isCallExp !is null,
        );

    return FullExpressionEnd.Operand(isStorage: result.isIndexExp !is null);
}
