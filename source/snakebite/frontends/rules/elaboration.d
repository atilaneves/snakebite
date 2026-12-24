module snakebite.frontends.rules.elaboration;


private:


import snakebite.frontends.rules.instances: Instance, Instances;
import snakebite.frontends.rules.meanings: Meaning, Meanings;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.representation:
    Node, Representation, SlotUse;


// Where the source of a node is, for the rules: the names in it mean what
// they mean in this module and this instance.
package(snakebite.frontends) struct Scope {
    package const(Representation)* syntax;
    package uint module_;
    // The instance, or `Instances.none` at the level of the module.
    package uint instance = Instances.none;

    package(snakebite.frontends) this(
        const(Representation)* syntax, in uint module_,
    ) @safe @nogc nothrow pure {
        this(syntax, module_, Instances.none);
    }

    package this(
        const(Representation)* syntax, in uint module_, in uint instance,
    ) @safe @nogc nothrow pure {
        this.syntax = syntax;
        this.module_ = module_;
        this.instance = instance;
    }

    package Node node(in uint index) const @safe @nogc nothrow pure {
        return syntax.nodes[index];
    }

    package uint after(in uint index) const @safe @nogc nothrow pure {
        return syntax.after(index);
    }

    package bool isAbsent(in uint index) const @safe @nogc nothrow pure {
        return node(index).kind == Node.Kind.absent;
    }

    // The number of the identifier that the name `node` is.
    package uint identifierAt(in uint index) const @safe @nogc nothrow pure {
        return syntax.names[node(index).operand];
    }
}


// What the rules know of the declarations of a compile. `Host` gives the
// syntax when the rules ask for it. The host has:
//   `syntaxOf(module_)`: the representation of a module;
//   `importedModule(module_, import_)`: the number of the module that the
//     import with the index `import_` names;
//   `hasImported(module_, import_)`: whether there is such a module;
//   `objectModule`: the number of the module that each module imports;
//   `areInOnePackage(first, second)`: whether two modules are;
//   `spellingOf(identifier)`: the text of an identifier, for a message;
//   `demandDeclaration(module_, declaration)`,
//   `demandCondition(module_, condition)`,
//   `demandBody(module_, template_)`: read the text of an item if nothing
//     did before;
//   `readBody(module_, template_)`: as `demandBody`, for a module of the
//     program; the result says whether the text is valid.
package(snakebite.frontends) struct Elaboration(Host) {
    @disable this(this);

    package Host* host;
    package Meanings meanings;
    package Instances instances;
    // The arguments of the requests that are being read, the innermost last.
    package Column!Meaning arguments;
    // For each module, what its names mean in it, by their index in
    // `Representation.names`.
    package Column!(Names*) names;
    // The declarations of the types that a source declares.
    package Column!DeclaredType declaredTypes;
    // The sequence whose length `$` is, or no meaning.
    package Meaning indexedSequence;
    // How many instances are being made.
    package uint depth;

    @disable this();

    package(snakebite.frontends) this(Host* host) {
        // Estimates for a program that imports a module of traits.
        enum numExpectedTypes = 1024;
        enum numExpectedInstances = 4096;

        this.host = host;
        meanings = Meanings(numExpectedTypes);
        instances = Instances(numExpectedInstances);
    }

    package Scope scopeOf(in uint instance) {
        const item = instances.items[instance];
        return Scope(host.syntaxOf(item.module_), item.module_, instance);
    }

    // The index in `Instances.slots` of the slot that `use` names in
    // `scope_`.
    package uint slotAt(in Scope scope_, in SlotUse use) const
        @safe @nogc nothrow pure
    {
        return instances.items[instanceAt(scope_, use.depth)].firstSlot
            + use.slot;
    }

    // The instance that is `depth` instances out of the one of `scope_`.
    package uint instanceAt(in Scope scope_, in uint depth) const
        @safe @nogc nothrow pure
    {
        uint instance = scope_.instance;
        foreach (_; 0 .. depth)
            instance = instances.items[instance].outer;
        return instance;
    }

    package void bind(in Scope scope_, in uint slot, in Meaning meaning)
        @safe @nogc nothrow pure
    {
        instances.slots[slotAt(scope_, SlotUse(/*depth*/ 0, slot))] = meaning;
    }

    package Meaning meaningIn(in Scope scope_, in uint slot) const
        @safe @nogc nothrow pure
    {
        return instances.slots[slotAt(scope_, SlotUse(/*depth*/ 0, slot))];
    }
}


// What the names of one module mean.
package struct Names {
    package Column!Meaning meanings;
    // Whether a lookup in the public imports of the module is not done yet.
    package bool isSearched;
}


// The declaration of an enum, a struct, a union, a class or an interface.
package struct DeclaredType {
    package uint module_;
    package uint node;
}
