module snakebite.frontends.rules.jumps;


// `break`, `continue`, `goto` and labels.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.lifetimes: leave;
import snakebite.frontends.rules.statements: Exits, Flow, statement;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: Node;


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
    // Whether the block has ended that `lastVariable` is in.
    package bool isClosed;
    // Whether the code after it is written.
    package bool isWritten;
    // Whether a `break` with its name leaves its statement.
    package bool isLeft;
}


// A `goto` whose label comes after it.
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
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Not `auto`, which is `const` here: it goes to the ones outside.
    uint index = elaboration.targets.length;
    while (index != reading.firstTarget) {
        const each = elaboration.targets[--index];
        const isWanted = hasLabel
            ? each.label == label
            : isBreak || each.kind != Target.Kind.switch_;
        if (!isWanted)
            continue;
        // D has no `continue` of a `switch`.
        const hasTarget = each.kind != Target.Kind.staticLoop
            && (isBreak || each.kind != Target.Kind.switch_);
        if (!hasTarget)
            break;
        leave(reading, each.firstLive);
        const jump = reading.jump;
        if (reading.isReached(index)) {
            // `auto`: it gets the jump.
            auto target = &elaboration.targets[index];
            reading.addPending(
                isBreak ? target.breaks : target.continues,
                jump,
            );
            if (isBreak)
                target.isBroken = true;
            else
                target.isContinued = true;
        }
        if (isBreak && hasLabel)
            leaveLabel(reading, label);
        return Flow(Exits.init, Exits(
            breaks: isBreak && !hasLabel,
            continues: !isBreak,
            jumps: hasLabel,
        ));
    }
    reading.invalid;
    return Flow.init;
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
        // D: "`goto` skips declaration of variable".
        if (label.isClosed) {
            reading.invalid;
            return Flow.init;
        }
        if (!label.isWritten && reading.isWritten)
            stopAtUnwritten(reading, node);
        leave(reading, label.firstLive);
        reading.jump(label.place);
        return jumping;
    }
    // `auto`: it gets the jump.
    auto forward = Goto(
        name: name,
        node: node,
        lastVariable: reading.visible.last,
        numLives: reading.numLives,
        isWritten: reading.isWritten,
    );
    const jump = reading.jump;
    if (reading.isWritten)
        reading.addPending(forward.jump, jump);
    elaboration.gotos.put(forward);
    return jumping;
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
        if (visible > forward.lastVariable) {
            reading.invalid;
            return Flow.init;
        }
        if (forward.isWritten && !reading.isWritten)
            stopAtUnwritten(reading, node);
        if (forward.numLives != reading.numLives)
            reading.notImplemented(
                forward.node,
                "a `goto` out of the scope of a variable with a destructor",
            );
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


// The body of a function ends: D refuses a `goto` to a label that it does not
// have.
package void endJumps(Reading)(ref Reading reading) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (index; reading.firstGoto .. elaboration.gotos.length)
        if (!elaboration.gotos[index].isResolved)
            reading.invalid;
}
