module snakebite.frontends.syntax.imports;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.source: Source;


// The module declaration and the import declarations of a source file, as its
// tokens give them. No declaration is read, so the import declarations in a
// function body, in a template and under a condition are here too.
package(snakebite) struct ImportText {
    // The name that the module declaration gives, or null with none.
    package(snakebite) string moduleName;
    // The tokens of the import declarations, in the order of the text, with
    // a space after each.
    package(snakebite) string imports;
}


// Null when the text has a syntax error that the search finds.
package(snakebite) imported!"std.typecons".Nullable!ImportText importTextOf(
    Source source, ref Identifiers identifiers,
) @trusted {
    import snakebite.frontends.syntax.lexer: Lexer;
    import snakebite.frontends.syntax.token: Keyword, Token;
    import std.array: Appender;
    import std.typecons: Nullable, nullable;

    auto lexer = Lexer(source, &identifiers);
    Appender!string moduleName, imports;

    // Puts the tokens from `token` to the next `;` in `output`, each with
    // `separator` after it. False if there is no `;`.
    bool putDeclaration(
        ref Appender!string output, Token token, in string separator,
    ) {
        for (; token != Token.Kind.semicolon; token = lexer.next) {
            if (token == Token.Kind.end || token == Token.Kind.malformed)
                return false;
            output.put(source.text[token.start .. token.end]);
            output.put(separator);
        }
        return true;
    }

    while (true) {
        const token = lexer.next;
        if (token == Token.Kind.end)
            return ImportText(moduleName[], imports[]).nullable;
        if (token == Token.Kind.malformed)
            return Nullable!ImportText.init;
        if (token == Keyword.import_) {
            const first = lexer.next;
            // `import("file")` is an expression.
            if (first == Token.Kind.parenOpen)
                continue;
            if (!putDeclaration(imports, first, " "))
                return Nullable!ImportText.init;
            imports.put("; ");
        } else if (token == Keyword.module_) {
            const first = lexer.next;
            // `is(symbol == module)` is an expression.
            if (first == Token.Kind.parenClose)
                continue;
            if (!putDeclaration(moduleName, first, ""))
                return Nullable!ImportText.init;
        }
    }
}
