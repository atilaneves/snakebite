module snakebite.frontends.rules.jumps;


// `break`, `continue`, `goto` and labels.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.statements: Flow, statement;
import snakebite.frontends.rules.lifetimes: StoredValue;
import snakebite.frontends.rules.unwinding: endExit, goThrough, leave, Way;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: Node;
import snakebite.language.control.protection: Exits = StatementExits;
import std.typecons: Nullable;


// A loop or a `switch` that the rules are reading.
package struct Target {
    package enum Kind {
        switch_,
        // A loop that the program runs.
        loop,
        // A `foreach` over a sequence. The compiler runs it, and the code has
        // its body one time for each element.
        sequenceLoop,
        // A `static foreach`. D permits no `break` and no `continue` of it.
        staticLoop,
    }

    package CodeWriter.PendingJumps breaks;
    package CodeWriter.PendingJumps continues;
    // Whether a path of the program goes to the end of it with a `break`, or to
    // the next iteration with a `continue`.
    package bool isBroken;
    package bool isContinued;
    package Kind kind;
    // The name of the label before it, or none.
    package IdentifierNumber label;
    // The first variable in `Elaboration.lives` that is in it.
    package uint firstLive;
}


// The last variables that a statement can use. Each variable of a function has
// a number, from 1 on.
package struct Visible {
    @safe @nogc nothrow pure:

    // None is 0.
    package uint last;
    // Whether the last one is not in the frame. dmd looks at the last variable
    // of a label only, and permits a `goto` to skip one that is not in the
    // frame.
    package bool isLastOutside;
    // The last one that no case of a `switch` can skip.
    package uint lastForCase;

    // The last variable that no `goto` can skip, for a label here.
    private uint lastForLabel() const {
        return isLastOutside ? 0 : last;
    }
}


// A label of the function that the rules are reading.
package struct Label {
    package IdentifierNumber name;
    // The instruction after it.
    package size_t place;
    package uint lastVariable;
    package uint firstLive;
    // Whether the block has ended that `lastVariable` is in, or the scope or
    // the statement of a guard that the label is in.
    package bool isClosed;
    // Whether the code after it is written.
    package bool isWritten;
    // Whether a `break` with its name leaves its statement.
    package bool isLeft;
}


// A `goto` whose label comes after it. The scopes that end before the label
// comes take it with them: `numLives` is what the code has to end where `jump`
// is now.
package struct Goto {
    package IdentifierNumber name;
    package NodeIndex node;
    package CodeWriter.PendingJumps jump;
    package uint lastVariable;
    package uint numLives;
    // Whether the code of it is written.
    package bool isWritten;
    package bool isResolved;
}


// Starts a loop or a `switch`. The result is for `endTarget`.
package uint startTarget(Reading)(ref Reading reading, in Target.Kind kind) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const index = elaboration.targets.length;
    elaboration.targets.put(Target(
        kind: kind,
        label: reading.takeLabel,
        firstLive: reading.numLives,
    ));
    return index;
}


// The `continue`s of the loop up to now go to the next instruction. Returns
// whether there is one that a path comes from.
package bool resolveContinues(Reading)(ref Reading reading, in uint target) {
    // `auto`: it loses its jumps.
    auto loop = &reading.elaboration.targets[target];
    reading.resolveHere(loop.continues);
    const isContinued = loop.isContinued;
    loop.isContinued = false;
    return isContinued;
}


// The loop or the `switch` ends at the next instruction. Returns whether a path
// comes from a `break`.
package bool endTarget(Reading)(ref Reading reading, in uint target) {
    // `auto`: it loses its jumps.
    auto ended = &reading.elaboration.targets[target];
    reading.resolveHere(ended.breaks);
    const isBroken = ended.isBroken;
    reading.elaboration.targets.truncate(target);
    return isBroken;
}


// `break` or `continue`, with a label or without one.
package Flow leaveTarget(Reading)(ref Reading reading, in NodeIndex node) {
    const item = reading.node(node);
    const isBreak = item.kind == Node.Kind.break_
        || item.kind == Node.Kind.breakTo;
    const hasLabel = item.kind == Node.Kind.breakTo
        || item.kind == Node.Kind.continueTo;
    const label = hasLabel
        ? reading.source.identifierOf(item.name)
        : IdentifierNumber.init;
    const target = targetOf(reading, isBreak, label);
    if (target.isNull) {
        if (hasLabel)
            checkNoCleanup(reading, node);
        reading.invalid;
        return Flow.init;
    }
    const kind = isBreak ? Way.Kind.break_ : Way.Kind.continue_;
    leaveInWay(reading, Way(kind, target.get));
    if (isBreak && hasLabel)
        leaveLabel(reading, label);
    return Flow(Exits.init, Exits(
        breaks: isBreak && !hasLabel,
        continues: !isBreak,
        jumps: hasLabel,
    ));
}


// The number in `Elaboration.targets` of what a `break` or a `continue`, as
// `isBreak` says, leaves here. `label` is its label, or none. Null when D
// permits no such statement.
private Nullable!uint targetOf(Reading)(
    ref Reading reading,
    in bool isBreak,
    in IdentifierNumber label,
) {
    foreach_reverse (
        index;
        reading.firstTarget .. reading.elaboration.targets.length
    ) {
        const each = reading.elaboration.targets[index];
        const isWanted = label.isNone
            ? isBreak || each.kind != Target.Kind.switch_
            : each.label == label;
        if (!isWanted)
            continue;
        // D has no `continue` of a `switch`.
        const hasTarget = each.kind != Target.Kind.staticLoop
            && (isBreak || each.kind != Target.Kind.switch_);
        return hasTarget ? Nullable!uint(index) : Nullable!uint.init;
    }
    return Nullable!uint.init;
}


// The jump `way` goes on: from its statement, or from the end of the statement
// of a guard that it went through.
package void jumpOn(Reading)(ref Reading reading, in Way way) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.switches: jumpToCase;

    final switch (way.kind) with (Way.Kind) {
        case break_, continue_:
            return leaveInWay(reading, way);
        case backward:
            return jumpToLabel(reading, way);
        case forward:
            return waitForLabel(reading, way.target);
        case gotoCase, gotoNextCase, gotoDefault:
            return jumpToCase(reading, way);
        case return_:
            internalFailure("a `return` is not a jump");
    }
}


// Control goes out of a loop or a `switch` in the way `way`.
private void leaveInWay(Reading)(ref Reading reading, in Way way) {
    const firstLive = reading.elaboration.targets[way.target].firstLive;
    if (!leave(reading, firstLive, way))
        return;
    const jump = reading.jump;
    endExit(reading);
    if (!reading.isReached(way.target))
        return;
    // `auto`: it gets the jump.
    auto left = &reading.elaboration.targets[way.target];
    const isBreak = way.kind == Way.Kind.break_;
    reading.addPending(isBreak ? left.breaks : left.continues, jump);
    if (isBreak)
        left.isBroken = true;
    else
        left.isContinued = true;
}


private void jumpToLabel(Reading)(ref Reading reading, in Way way) {
    const label = reading.elaboration.labels[way.target];
    if (!leave(reading, label.firstLive, way))
        return;
    reading.jump(label.place);
    endExit(reading);
}


// The `goto` with the number `number`, whose label comes later, jumps from
// here.
private void waitForLabel(Reading)(ref Reading reading, in uint number) {
    const jump = reading.jump;
    // `auto`: it gets the jump.
    auto forward = &reading.elaboration.gotos[number];
    forward.numLives = reading.numLives;
    if (forward.isWritten)
        reading.addPending(forward.jump, jump);
}


// Stops when the statement at `node`, which has no target in the statement of
// a guard, is in one: dmd permits some of the jumps out of it.
package void checkNoCleanup(Reading)(ref Reading reading, in NodeIndex node) {
    if (reading.hasUnwinding && reading.unwinding.isInCleanup)
        reading.notImplemented(
            node,
            "a jump to a label or a case out of the statement of a guard",
        );
}


// The code has a `break` of the statement with the label `name`.
private void leaveLabel(Reading)(
    ref Reading reading,
    in IdentifierNumber name,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstLabel .. elaboration.labels.length)
        if (elaboration.labels[index].name == name)
            elaboration.labels[index].isLeft = true;
}


// The exits of a jump into another statement, for dmd.
package enum Flow jumping = Flow(Exits.init, Exits(jumps: true));


package Flow gotoStatement(Reading)(ref Reading reading, in NodeIndex node) {
    const name = reading.source.identifierOf(reading.node(node).name);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstLabel .. elaboration.labels.length) {
        const label = elaboration.labels[index];
        if (label.name != name)
            continue;
        // D: "`goto` skips declaration of variable", or a jump out of the
        // statement of a guard or into one.
        if (label.isClosed || index < reading.firstLabelOfGuard) {
            reading.invalid;
            return Flow.init;
        }
        if (!label.isWritten && reading.isWritten)
            stopAtUnwritten(reading, node);
        if (label.firstLive > reading.numLives)
            stopAtScope(reading, node);
        jumpToLabel(reading, Way(Way.Kind.backward, index));
        return jumping;
    }
    waitForLabel(reading, numberOfGoto(reading, name, node));
    return jumping;
}


// The number of the `goto` at `node` to the label `name`, which comes later:
// that of an earlier one for the same label when the code after both is the
// same.
private uint numberOfGoto(Reading)(
    ref Reading reading,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstGotoOfGuard .. elaboration.gotos.length) {
        const other = elaboration.gotos[index];
        // The variables of the earlier one are a part of those of this one, so
        // D refuses this one where it refuses the earlier one.
        if (other.name == name && !other.isResolved
                && other.numLives == reading.numLives
                && other.isWritten == reading.isWritten)
            return index;
    }
    return elaboration.gotos.put(Goto(
        name: name,
        node: node,
        lastVariable: reading.visible.last,
        isWritten: reading.isWritten,
    ));
}


private noreturn stopAtScope(Reading)(ref Reading reading, in NodeIndex node) {
    reading.notImplemented(
        node,
        "a `goto` into the scope of a value with a destructor",
    );
}


private noreturn stopAtUnwritten(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    reading.notImplemented(
        node,
        "a jump into a statement that nothing else reaches",
    );
}


// `name: statement`.
package Flow labelStatement(Reading)(ref Reading reading, in NodeIndex node) {
    const nameNode = reading.firstChild(node);
    const name = reading.source.identifierAt(nameNode);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstLabel .. elaboration.labels.length)
        if (elaboration.labels[index].name == name) {
            reading.invalid;
            return Flow.init;
        }
    const place = reading.targetHere;
    const visible = reading.visible.lastForLabel;
    const own = elaboration.labels.length;
    elaboration.labels.put(Label(
        name: name,
        place: place,
        lastVariable: visible,
        firstLive: reading.numLives,
        isWritten: reading.isWritten,
    ));
    foreach (index; reading.firstGoto .. elaboration.gotos.length) {
        // `auto`: it loses its jump.
        auto forward = &elaboration.gotos[index];
        if (forward.name != name || forward.isResolved)
            continue;
        forward.isResolved = true;
        // D permits no jump into the statement of a guard or into its scope.
        const isIntoGuard = index < reading.firstGotoOfGuard
            || hasGuardFrom(reading, forward.numLives);
        if (visible > forward.lastVariable || isIntoGuard) {
            reading.invalid;
            return Flow.init;
        }
        if (forward.isWritten && !reading.isWritten)
            stopAtUnwritten(reading, node);
        if (forward.numLives != reading.numLives)
            stopAtScope(reading, forward.node);
        reading.resolve(forward.jump, place);
    }
    reading.addLabel;

    // `auto`: the statement changes it.
    auto result = Flow(Exits(falls: true), Exits(falls: true));
    // `auto`: a loop goes over it.
    auto statements = reading.source.childrenAfter(node, nameNode);
    foreach (each; statements) {
        reading.label = isTarget(reading.node(each).kind)
            ? name
            : IdentifierNumber.init;
        result.follow(statement(reading, each));
    }
    // For dmd, control comes to the end also when nothing reaches the `break`.
    if (elaboration.labels[own].isLeft)
        result.assumed.falls = true;
    return result;
}


// Whether one of the values to end from the one with the number `first` on is a
// guard.
private bool hasGuardFrom(Reading)(ref Reading reading, in uint first) {
    foreach (i; first .. reading.numLives)
        if (!reading.live(i).guard.isNull)
            return true;
    return false;
}


// Whether a statement of `kind` is one that `break` can leave.
private bool isTarget(in Node.Kind kind) @safe @nogc nothrow pure {
    with (Node.Kind)
        return kind == while_ || kind == do_ || kind == for_
            || kind == switch_ || kind == finalSwitch || kind == foreach_;
}


// Whether control can come into the statement at `node` from another place
// than the one before it.
package bool hasEntry(Reading)(ref const Reading reading, in NodeIndex node) {
    foreach (item; reading.source.tree(node))
        with (Node.Kind)
            if (item.kind == case_ || item.kind == caseRange
                    || item.kind == default_ || item.kind == label)
                return true;
    return false;
}


// A block of the function ends. After it, one can use the variables `outer`.
package void endBlock(Reading)(ref Reading reading, in Visible outer) {
    reading.visible = outer;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstLabel .. elaboration.labels.length)
        if (elaboration.labels[index].lastVariable > outer.last)
            elaboration.labels[index].isClosed = true;
}


// The scope of the guard with the number `live` in `Elaboration.lives` ends: D
// permits no jump into it.
package void closeScopeOf(Reading)(ref Reading reading, in uint live) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstLabel .. elaboration.labels.length)
        if (elaboration.labels[index].firstLive > live)
            elaboration.labels[index].isClosed = true;
}


// Whether a path of the program goes with a `goto` out of the scope of the
// value `live`, to a label that comes later.
package bool hasGotoOutOf(Reading)(ref Reading reading, in uint live) {
    bool result;
    eachOutOf(reading, live, (in uint number) { result = true; });
    return result;
}


// Each such `goto` runs the statement of the guard `guard`, whose number in
// `Elaboration.lives` is `live`, and then goes on.
package void sendThroughGuard(Reading)(
    ref Reading reading,
    in uint live,
    in uint guard,
) {
    eachOutOf(reading, live, (in uint number) {
        land(reading, number);
        goThrough(reading, guard, Way(Way.Kind.forward, number));
    });
    leaveValue(reading, live);
}


// Each such `goto` destroys `value`, whose number in `Elaboration.lives` was
// `live`, and then goes on. `falls` says whether the code before the position
// gets here.
package void sendThroughEnd(Reading)(
    ref Reading reading,
    in uint live,
    in StoredValue value,
    in bool falls,
) {
    import snakebite.frontends.rules.lifetimes: destroy;

    if (!hasGotoOutOf(reading, live))
        return;
    CodeWriter.PendingJumps over;
    if (falls)
        reading.addPending(over, reading.jump);
    eachOutOf(reading, live, (in uint number) {
        land(reading, number);
        // The end of the scope counts what it throws.
        reading.uncounted({ destroy(reading, value); });
        waitForLabel(reading, number);
    });
    reading.resolveHere(over);
}


// The jump of the `goto` with the number `number` goes to the next instruction.
private void land(Reading)(ref Reading reading, in uint number) {
    // `auto`: it loses its jump.
    auto forward = &reading.elaboration.gotos[number];
    reading.resolveHere(forward.jump);
}


// No `goto` that waits for its label has to end the value `live` any more.
package void leaveValue(Reading)(ref Reading reading, in uint live) {
    import std.algorithm.comparison: min;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstGoto .. elaboration.gotos.length) {
        // `auto`: it changes.
        auto forward = &elaboration.gotos[index];
        forward.numLives = min(forward.numLives, live);
    }
}


// Calls `each` with the number of each `goto` in the code that waits for its
// label and that has the value `live` to end.
private void eachOutOf(Reading)(
    ref Reading reading,
    in uint live,
    scope void delegate(in uint) each,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstGoto .. elaboration.gotos.length) {
        const forward = elaboration.gotos[index];
        if (!forward.isResolved && forward.isWritten && forward.numLives > live)
            each(index);
    }
}


// The statement of a guard ends. `firstLabel` is the number of the first label
// in it. D permits no jump into it.
package void closeGuard(Reading)(ref Reading reading, in uint firstLabel) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; firstLabel .. elaboration.labels.length)
        elaboration.labels[index].isClosed = true;
}


// The body of a function ends: D refuses a `goto` to a label that it does not
// have. The statement of a guard that runs at each end of its scope is as such
// a body.
package void endJumps(Reading)(ref Reading reading) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstGotoOfGuard .. elaboration.gotos.length)
        if (!elaboration.gotos[index].isResolved)
            reading.invalid;
}
