module snakebite.frontends.syntax.aliasassignments;


private:


import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation: Node, SlotUse;


// Checks the assignments to an alias in the block of the template that the
// text is in, whose nodes start at `first`. D permits one only before anything
// reads the alias, except the values of such assignments. This frontend does
// not know when dmd reads it, so it takes only a block where no text before
// the last assignment has the name of the alias.
package void checkAliasAssignments(ref Parser parser, in NodeIndex first)
    @safe
{
    // Not `auto`, which is `const` here: it goes over the nodes.
    NodeIndex index = first;
    NodeIndex loopEnd = first;
    while (index != parser.nextNode) {
        const node = parser.node(index);
        // What is after an assignment in a loop is before the next one.
        const isOuterLoop = node.kind == Node.Kind.staticForeach
            && index.value >= loopEnd.value;
        if (isOuterLoop)
            loopEnd = node.end;
        if (node.kind == Node.Kind.aliasAssign) {
            const isInLoop = index.value < loopEnd.value;
            const end = isInLoop ? loopEnd : node.end;
            checkBefore(parser, first, end, node.memberSlot);
        }
        index = NodeIndex(index.value + 1);
    }
}


// Stops unless the nodes from `first` to `end` have a declaration of an alias
// with `slot`, no other declaration of it, and no use of it but in the values
// of assignments to it.
private void checkBefore(
    ref Parser parser,
    in NodeIndex first,
    in NodeIndex end,
    in MemberSlot slot,
) @safe {
    bool isDeclared;
    // Not `auto`, which is `const` here: it goes over the nodes.
    NodeIndex index = first;
    while (index.value < end.value) {
        const node = parser.node(index);
        if (node.kind == Node.Kind.aliasAssign && node.memberSlot == slot) {
            index = node.end;
            continue;
        }
        // The parser reads the text of these later.
        const isHidden = node.kind == Node.Kind.template_
            || node.kind == Node.Kind.functionLiteral;
        const isUse = node.kind == Node.Kind.slot
            && node.slotUse == SlotUse(/*depth*/ 0, slot);
        const isOther = node.declaresMember && node.memberSlot == slot
            && node.kind != Node.Kind.alias_;
        if (isHidden || isUse || isOther)
            parser.syntax.notImplemented(
                index,
                "an assignment to an alias in this template",
            );
        isDeclared = isDeclared
            || (node.kind == Node.Kind.alias_ && node.memberSlot == slot);
        index = NodeIndex(index.value + 1);
    }
    if (!isDeclared)
        parser.syntax.notImplemented(
            first,
            "an assignment to a name that is no alias",
        );
}
