//! Replaced by an application's own `msgpack` module when Dusty is built with
//! `msgpack=custom`.

comptime {
    @compileError(
        "Dusty was built with msgpack=custom, but no MessagePack module was injected; " ++
            "call dusty_dep.module(\"dusty\").addImport(\"msgpack\", custom_msgpack.module(\"msgpack\"))",
    );
}
