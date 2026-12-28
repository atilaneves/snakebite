module snakebite.frontends.syntax.nodewriter;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: NodeIndex, Number;
import snakebite.frontends.syntax.representation: Node, Representation;


// Adds nodes to a representation in the order of the text.
//
// That is the order of the nodes too, but for one case: the parser knows an
// operator only after its left operand, and the node of the operator comes
// before it. The writer keeps such a late parent apart. When it has the full
// expression, it moves each node one time to the place that leaves room for
// the late parents before it. So an expression takes a time that is linear in
// its length, and the nodes are in prefix order before a rule reads them.
// Until then, an index counts the nodes that are there with no late parent.
package struct NodeWriter {
    @safe nothrow pure:

    private Representation* _syntax;

    // The number of a late parent in its expression.
    package alias LateIndex = Number!"late parent";

    private static struct LateParent {
        private Node _node;
        // Its first child.
        private NodeIndex _first;
        // The late parent that is a child of this one and has the same first
        // child, or none.
        private LateIndex _inner;
    }
    private Column!(LateParent, LateIndex) _lateParents;

    private NodeIndex _expressionStart;
    // For each node of the expression, the outermost late parent whose first
    // child it is, or none.
    private Column!LateIndex _outermost;
    // For each node of the expression that has moved, its new place.
    private Column!NodeIndex _places;

    // The end of the last node that can assign to something. A call can, and
    // so can a name of a function, which a trait can give too.
    private NodeIndex _lastAssignmentEnd = NodeIndex(0);

    package this(Representation* syntax) @nogc {
        _syntax = syntax;
    }

    // The index that the next node gets.
    package NodeIndex next() const @nogc {
        return _syntax.nextNode;
    }

    package NodeIndex add(in Node node, in uint position) {
        const index = _syntax.addNode(node, position);
        if (node.assigns)
            _lastAssignmentEnd = next;
        return index;
    }

    // Ends `parent`, whose last child is the last node.
    package void close(in NodeIndex parent) {
        // `auto`: it gets its end.
        auto node = _syntax.node(parent);
        end(node, parent);
        _syntax.setNode(parent, node);
    }

    // Makes the nodes from `first` to the last one the start of a late parent.
    // `endLate` takes the result.
    package LateIndex startLate(in NodeIndex first, in Node parent) {
        const index = _lateParents.next;
        noteNodes;
        // `auto`: it gets the new late parent.
        auto outermost = &_outermost[first.value - _expressionStart.value];
        _lateParents.put(LateParent(parent, first, *outermost));
        *outermost = index;
        return index;
    }

    // Makes the nodes from `first` to the last one the children of `parent`.
    package void wrap(in NodeIndex first, in Node parent) {
        endLate(startLate(first, parent));
    }

    // The kind of the outermost late parent whose nodes start at `first`, or
    // `Node.Kind.absent` when there is none.
    package Node.Kind kindOfLate(in NodeIndex first) const @nogc {
        const offset = first.value - _expressionStart.value;
        if (offset >= _outermost.length || _outermost[offset].isNone)
            return Node.Kind.absent;
        return _lateParents[_outermost[offset]]._node.kind;
    }

    // The nodes from `first` on, which an expression in parentheses has, end at
    // the last node.
    package void noteParentheses(in NodeIndex first) @nogc {
        const kind = kindOfLate(first);
        if (kind == Node.Kind.dot || kind == Node.Kind.instance) {
            const outermost =
                _outermost[first.value - _expressionStart.value];
            _lateParents[outermost]._node.setInParentheses;
            return;
        }
        // `auto`: it gets the flag.
        auto node = _syntax.node(first);
        const isName = kind == Node.Kind.absent
            && (node.isIdentifier || node.kind == Node.Kind.moduleScope);
        if (!isName)
            return;
        node.setInParentheses;
        _syntax.setNode(first, node);
    }

    // Notes that D reads the text whose nodes start at `first`, which is not in
    // parentheses, as a type when all of it can be one. It starts with a
    // `typeof`.
    package void noteType(in NodeIndex first) @nogc {
        const offset = first.value - _expressionStart.value;
        if (offset >= _outermost.length)
            return;
        auto suffix = Node.Kind.absent;
        // Not `auto`, which is `const` here: it goes to each suffix.
        LateIndex each = _outermost[offset];
        for (; !each.isNone; each = _lateParents[each]._inner) {
            suffix = _lateParents[each]._node.kind;
            with (Node.Kind)
                if (suffix != dot && suffix != instance && suffix != index
                        && suffix != slice && suffix != pointer)
                    return;
        }
        // The last one is next to the `typeof`.
        if (suffix != Node.Kind.dot)
            return;
        // `auto`: it gets the flag.
        auto node = _syntax.node(first);
        node.setInType;
        _syntax.setNode(first, node);
    }

    // Whether the nodes from `first` on, which an expression has, are an index
    // of a slice, as `a[][b]`, or an index of such an index.
    package bool isIndexOfSlice(in NodeIndex first) const @nogc {
        const offset = first.value - _expressionStart.value;
        if (offset >= _outermost.length)
            return false;
        // Not `auto`, which is `const` here: it goes to the base of each index.
        LateIndex base = _outermost[offset];
        bool isIndex;
        while (!base.isNone
                && _lateParents[base]._node.kind == Node.Kind.index) {
            isIndex = true;
            base = _lateParents[base]._inner;
        }
        return isIndex && !base.isNone
            && _lateParents[base]._node.kind == Node.Kind.slice;
    }

    // Whether the nodes from `first` on, a type that is the last part of an
    // expression, are `a[b]`, with or without qualifiers around it.
    package bool isIndexedType(in NodeIndex first) const @nogc {
        const offset = first.value - _expressionStart.value;
        const isLate =
            offset < _outermost.length && !_outermost[offset].isNone;
        const kind = isLate
            ? _lateParents[_outermost[offset]]._node.kind
            : _syntax.node(first).kind;
        return kind == Node.Kind.index || (kind == Node.Kind.qualified
            && isIndexedType(_syntax.firstChild(first)));
    }

    // Takes back the nodes from `first` on, which are complete, and the late
    // parents of them. They can be a part of an expression.
    package void takeBack(in NodeIndex first) @nogc {
        import std.algorithm.comparison: max, min;

        _syntax.takeBackNodes(first);
        const start = _expressionStart.value;
        const numBefore = max(first.value, start) - start;
        _outermost.truncate(min(_outermost.length, numBefore));
        while (_lateParents.length != 0
                && _lateParents.items[$ - 1]._first.value >= first.value)
            _lateParents.truncate(_lateParents.length - 1);
        if (_lastAssignmentEnd.value > first.value)
            _lastAssignmentEnd = first;
    }

    // Gives each node of the expression an item in `_outermost`.
    private void noteNodes() {
        foreach (_; _expressionStart.value + _outermost.length .. next.value)
            _outermost.put(LateIndex.init);
    }

    // Ends the late parent `index`, whose last child is the last node.
    package void endLate(in LateIndex index) {
        // `auto`: it gets its end.
        auto parent = &_lateParents[index];
        end(parent._node, parent._first);
    }

    // Ends `node`, whose nodes start at `first`.
    private void end(ref Node node, in NodeIndex first) @nogc {
        node.endAt(next);
        if (node.isAssignment || node.kind == Node.Kind.call
                || node.kind == Node.Kind.dot || node.kind == Node.Kind.new_
                || node.kind == Node.Kind.traits
                || node.kind == Node.Kind.mixedPart)
            _lastAssignmentEnd = next;
        node.assigns = _lastAssignmentEnd.value > first.value;
    }

    // An expression that is a part of no other one starts at the next node.
    package void startExpression() @nogc {
        _expressionStart = next;
        _lateParents.truncate(0);
        _outermost.truncate(0);
    }

    // The expression is complete: its nodes get their places.
    package void endExpression() {
        // `auto`: it goes down to zero.
        auto numLate = _lateParents.length;
        if (numLate == 0)
            return;

        noteNodes;
        const start = _expressionStart.value;
        const numNodes = _outermost.length;
        _places.truncate(0);
        _places.addUnset(numNodes);
        _syntax.addNodes(numLate);

        // The index after the last node that is before the end `end`, when
        // the nodes have their places.
        NodeIndex placeOfEnd(in NodeIndex end) {
            const lastNode = end.value - 1 - start;
            return NodeIndex(_places[lastNode].value + 1);
        }

        // From the last node to the first one: a node goes to a place that
        // no node has any more.
        foreach_reverse (offset; 0 .. numNodes) {
            const from = NodeIndex(start + offset);
            // `auto`: the late parents before the node get the next places.
            auto to = NodeIndex(from.value + numLate);
            // `auto`: a parent gets its new end.
            auto node = _syntax.node(from);
            const position = _syntax.positionOf(from);
            _places[offset] = to;
            if (node.isParent)
                node.endAt(placeOfEnd(node.end));
            _syntax.setNode(to, node, position);

            // The innermost late parent is next to its first child.
            // `auto`: it goes from each late parent to the one inside it.
            auto late = _outermost[offset];
            uint numHere;
            // `auto`: as `late`.
            for (auto each = late; !each.isNone;
                    each = _lateParents[each]._inner)
                ++numHere;
            numLate -= numHere;
            to = NodeIndex(from.value + numLate);
            for (; !late.isNone; late = _lateParents[late]._inner) {
                // `auto`: it gets its new end.
                auto parent = _lateParents[late]._node;
                parent.endAt(placeOfEnd(parent.end));
                _syntax.setNode(to, parent, position);
                to = NodeIndex(to.value + 1);
            }
        }
    }
}
