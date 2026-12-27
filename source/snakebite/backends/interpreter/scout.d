module snakebite.backends.interpreter.scout;


private:

import snakebite.frontend.ast: AddAssignExp, AddExp, AssertExp, AssignExp,
    CallExp, CastExp, ClassDeclaration, ClassReferenceExp, CmpExp, Declaration,
    DeclarationExp, DelegateExp, DeleteExp, DotVarExp, EqualExp, Expression,
    ExpStatement, FuncDeclaration, FuncExp, GotoCaseStatement,
    GotoDefaultStatement, GotoStatement, IndexExp, LogicalExp, MinAssignExp,
    MinExp, NewExp, nextOf, PostExp, SemanticTimeTransitiveVisitor, SliceExp,
    Statement, StringExp, StructLiteralExp, SymOffExp, ThisExp, ThrowExp,
    TryCatchStatement, TryFinallyStatement, TypeidExp, VarDeclaration, VarExp,
    WithStatement;
import snakebite.frontend.typefacts: baseType;
import snakebite.language.control.transfer: ScopePaths;
import snakebite.language.layout.lowered: LoweredExpressionTypes;
import snakebite.language.control.cases: gotoCaseTarget, gotoDefaultTarget;
import snakebite.frontend.dmd.functions: unresolvedCalleeOf;
import snakebite.frontend.typefacts: initializerValueOf;
import std.meta: staticIndexOf;
import snakebite.backends.interpreter.preparedfacts: PreparedFacts;


// Call readiness and control flow need the function currently being walked.
// Node-local facts belong to PreparedFacts instead of these execution hooks.
package struct Preparation {
    package void delegate(CallExp, FuncDeclaration) call;
    package void delegate(FuncDeclaration) reference;
    package void delegate(VarDeclaration) variable;
    package void delegate(ClassDeclaration) stackClass;
    package void delegate(DeleteExp) deletion;
    package void delegate(NewExp) constructor;
    package void delegate(TryCatchStatement) tryCatch;
    package void delegate(TryFinallyStatement) tryFinally;
    package void delegate(TryFinallyStatement, Statement) gotoOutOf;
    package void delegate(CallExp) valueCall;
}


// Every expression class that the transitive visitor can dispatch on.
private template ExpressionNodes() {
    import std.meta: AliasSeq, NoDuplicates;
    import std.traits: Parameters;

    private template Nodes(overloads...) {
        static if (overloads.length == 0)
            alias Nodes = AliasSeq!();
        else {
            alias Node = Parameters!(overloads[0])[0];
            static if (is(Node : Expression))
                alias Nodes = AliasSeq!(Node, Nodes!(overloads[1 .. $]));
            else
                alias Nodes = Nodes!(overloads[1 .. $]);
        }
    }

    alias ExpressionNodes = NoDuplicates!(Nodes!(
        __traits(getOverloads, SemanticTimeTransitiveVisitor, "visit")));
}


// Walks a function body the way execution does: into each statement, each
// expression and each `lowering`, and reports every function it can call
// by name, every static variable and every type that execution asks about.
package extern(C++) final class BodyScout: SemanticTimeTransitiveVisitor {
    alias visit = SemanticTimeTransitiveVisitor.visit;

    private Preparation _preparation;
    private PreparedFacts* _facts;
    package ScopePaths* scopePaths;
    package FuncDeclaration function_;
    // Whether the walk is inside an expression, and whether that expression
    // declares a value with a destructor.
    private bool _isInExpression;
    private bool _hasDestructor;

    package extern(D) this(PreparedFacts* facts, Preparation preparation) {
        _facts = facts;
        _preparation = preparation;
    }

    // A local declaration is walked only for what it executes: the
    // initializer of a variable and its destructor. A function, an alias
    // or an aggregate declared there has its own body, which a call or a
    // reference walks when it is prepared.
    override void visit(DeclarationExp expression) {
        fullExpression(expression, { walk(expression); });
    }

    private extern(D) void walk(DeclarationExp expression) {
        if (expression.type !is null)
            _facts.prepareType(expression.type);
        auto variable = expression.declaration.isVarDeclaration;
        if (variable is null)
            return;

        _facts.prepareType(variable.type);
        _facts.prepareZeroInitialized(variable.type);
        _preparation.variable(variable);
        if (variable._init !is null)
            if (auto initializer = variable._init.isExpInitializer)
                initializer.exp.accept(this);
        if (variable.edtor !is null) {
            _hasDestructor = true;
            variable.edtor.accept(this);
        }
    }

    // An expression that is not part of another one is a full expression.
    // Execution asks what an exception in it destroys.
    private extern(D) void fullExpression(
        Expression expression,
        scope void delegate() walk,
    ) {
        if (_isInExpression)
            return walk();

        _isInExpression = true;
        _hasDestructor = false;
        scope(exit) _isInExpression = false;
        walk();
        prepareEnds(expression);
    }

    private extern(D) void prepareEnds(Expression root) {
        if (_hasDestructor)
            _facts.prepareTemporaryEnds(function_, root);
    }

    // The transitive visitor walks the declaration of an `ExpStatement`
    // that holds one itself, and would go into a nested function's body.
    override void visit(ExpStatement statement) {
        if (statement.exp !is null)
            statement.exp.accept(this);
    }

    // A struct `with` executes an address initializer whose pointer type
    // need not occur in the original operand or the body.
    override void visit(WithStatement statement) {
        if (statement.wthis !is null) {
            _facts.prepareType(statement.wthis.type);
            initializerValueOf(statement.wthis._init.isExpInitializer)
                .accept(this);
        } else
            statement.exp.accept(this);
        if (statement._body !is null)
            statement._body.accept(this);
    }

    // The frontend has already built this instance, and the value that it
    // holds is the instance's fields, not a struct literal to plan.
    override void visit(ClassReferenceExp expression) {
        if (expression.type !is null)
            _facts.prepareType(expression.type);
    }

    override void visit(FuncExp expression) {
        if (expression.type !is null)
            _facts.prepareType(expression.type);
        _preparation.reference(expression.fd);
    }

    static foreach (Node; ExpressionNodes!()) {
        static if (!is(Node == DeclarationExp) && !is(Node == FuncExp)
                && !is(Node == ClassReferenceExp)) {
            override void visit(Node expression) {
                fullExpression(expression, { walk(expression); });
            }

            private extern(D) void walk(Node expression) {
                super.visit(expression);
                if (expression.type !is null)
                    _facts.prepareType(expression.type);
                handle(expression);
                static if (staticIndexOf!(Node, LoweredExpressionTypes) >= 0) {
                    if (expression.lowering !is null)
                        expression.lowering.accept(this);
                }
                static if (is(Node == NewExp)) {
                    if (expression.argprefix !is null)
                        expression.argprefix.accept(this);
                }
            }
        }
    }

    private extern(D) void handle(Expression) {
    }

    // The operands that are full expressions inside another one: see
    // `FullExpressionEnd.endsWithin` of
    // `snakebite.language.traversal.expressionend`.
    private extern(D) void handle(LogicalExp expression) {
        prepareEnds(expression.e2);
    }

    private extern(D) void handle(ThrowExp expression) {
        prepareEnds(expression.e1);
    }

    private extern(D) void handle(AssertExp expression) {
        if (expression.msg !is null)
            prepareEnds(expression.msg);
    }

    // The name of a function in a call is the call's own `f`, so only a
    // variable is a reference here.
    private extern(D) void handle(VarExp expression) {
        if (auto variable = expression.var.isVarDeclaration)
            _preparation.variable(variable);
    }

    private extern(D) void handle(CastExp expression) {
        if (expression.lowering is null)
            _facts.prepareCast(expression);
    }

    private extern(D) void handle(DelegateExp expression) {
        _preparation.reference(expression.func);
    }

    private extern(D) void handle(ThisExp expression) {
        if (expression.var !is null)
            reference(expression.var);
    }

    private extern(D) void handle(SymOffExp expression) {
        reference(expression.var);
    }

    // The callee that execution names: `f` when the frontend resolved it,
    // otherwise the function that the called expression names.
    private extern(D) void handle(CallExp expression) {
        auto callee = expression.f is null
            ? unresolvedCalleeOf(expression) : expression.f;
        if (callee !is null)
            _preparation.call(expression, callee);
        else
            _preparation.valueCall(expression);
    }

    // The one address of a literal's text is made at its first use.
    private extern(D) void handle(StringExp expression) {
        _facts.prepareString(expression);
    }

    // The layout of a bit field is worked out at its first access.
    private extern(D) void handle(DotVarExp expression) {
        auto field = expression.var.isVarDeclaration;
        if (field !is null && field.isBitFieldDeclaration !is null)
            _facts.prepareBitfield(field);
    }

    private extern(D) void handle(StructLiteralExp expression) {
        _facts.prepareLiteral(expression);
    }

    // A `scope` class instance lives in the frame, and its runtime
    // information is made when the program first needs it: the first
    // object of a class that a destructor makes is that one.
    private extern(D) void handle(NewExp expression) {
        import snakebite.language.storage.lifetime: NewPlan, planNew;

        if (expression.member !is null)
            _preparation.constructor(expression);

        const plan = planNew(expression);
        if (plan.destination == NewPlan.Destination.stack
                && plan.objectKind == NewPlan.ObjectKind.class_)
            _preparation.stackClass(
                expression.newtype.baseType.isTypeClass.sym);
    }

    private extern(D) void handle(DeleteExp expression) {
        _preparation.deletion(expression);
    }

    private extern(D) void handle(TypeidExp expression) {
        import snakebite.frontend.ast: isType;

        if (auto type = isType(expression.obj))
            _facts.prepareTypeInfo(type);
    }

    // Execution of each of these asks for the size of the element or the
    // pointee of an operand, and of nothing else below the operand's type.
    private extern(D) void handle(IndexExp expression) {
        element(expression.e1);
    }

    private extern(D) void handle(SliceExp expression) {
        element(expression.e1);
    }

    private extern(D) void handle(PostExp expression) {
        element(expression.e1);
    }

    private extern(D) void handle(AddExp expression) {
        element(expression.e1);
        element(expression.e2);
    }

    private extern(D) void handle(MinExp expression) {
        element(expression.e1);
    }

    private extern(D) void handle(AddAssignExp expression) {
        element(expression.e1);
    }

    private extern(D) void handle(MinAssignExp expression) {
        element(expression.e1);
    }

    private extern(D) void handle(EqualExp expression) {
        element(expression.e1);
    }

    private extern(D) void handle(CmpExp expression) {
        element(expression.e1);
    }

    private extern(D) void handle(AssignExp expression) {
        element(expression);
    }

    private extern(D) void element(Expression operand) {
        import snakebite.frontend.ast: Tarray, Tpointer, Tsarray;

        if (operand.type is null)
            return;

        auto base = operand.type.baseType;
        if (base.ty == Tpointer || base.ty == Tarray || base.ty == Tsarray)
            _facts.prepareType(base.nextOf);
    }

    private extern(D) void reference(Declaration declaration) {
        if (auto function_ = declaration.isFuncDeclaration)
            _preparation.reference(function_);
        else if (auto variable = declaration.isVarDeclaration)
            _preparation.variable(variable);
    }

    override void visit(TryCatchStatement statement) {
        super.visit(statement);
        _preparation.tryCatch(statement);
    }

    override void visit(TryFinallyStatement statement) {
        super.visit(statement);
        _preparation.tryFinally(statement);
    }

    // Whether a `finally` body runs when a `goto` leaves it depends on the
    // statement that the jump lands on, so each `try` that encloses the jump
    // is asked about that statement.
    override void visit(GotoStatement statement) {
        if (statement.label !is null && statement.label.statement !is null)
            gotoTo(statement, statement.label.statement);
    }

    override void visit(GotoCaseStatement statement) {
        if (auto target = gotoCaseTarget(statement))
            gotoTo(statement, target);
    }

    override void visit(GotoDefaultStatement statement) {
        if (auto target = gotoDefaultTarget(statement))
            gotoTo(statement, target);
    }

    private extern(D) void gotoTo(Statement jump, Statement destination) {
        foreach (frame; scopePaths.enclosing(jump))
            if (frame.cleanup)
                _preparation.gotoOutOf(
                    cast(TryFinallyStatement) frame.owner, destination);
    }
}
