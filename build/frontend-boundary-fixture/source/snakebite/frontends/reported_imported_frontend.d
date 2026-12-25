module snakebite.frontends.reported_imported_frontend;


// A type of the frontend package in a signature is an import too.
private void visit(imported!"snakebite.frontend.ast".Type type) {}
