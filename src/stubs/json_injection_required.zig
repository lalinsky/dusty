//! Replaced by an application's own `json` module when Dusty is built with
//! `json=custom`.

comptime {
    @compileError(
        "Dusty was built with json=custom, but no JSON module was injected; " ++
            "call dusty_dep.module(\"dusty\").addImport(\"json\", custom_json.module(\"json\"))",
    );
}
