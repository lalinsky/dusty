# Development

## Upgrading llhttp

`src/llhttp/` holds an unmodified copy of [llhttp](https://github.com/nodejs/llhttp)'s generated C sources. The copy is kept on the `llhttp-upstream` branch, which contains only that directory and one commit per imported version. Upgrades are merged from there into `main`, so `git log llhttp-upstream` shows every version that was imported, and each import's diff is exactly what changed upstream.

1. Download the `release/vX.Y.Z` tag (not `vX.Y.Z`, which has only the TypeScript sources):

   ```sh
   curl -sL https://github.com/nodejs/llhttp/archive/refs/tags/release/vX.Y.Z.tar.gz | tar xz
   ```

2. Import it on the vendor branch:

   ```sh
   git switch llhttp-upstream
   R=llhttp-release-vX.Y.Z
   cp $R/include/llhttp.h $R/src/llhttp.c $R/src/api.c $R/src/http.c $R/LICENSE src/llhttp/
   git add src/llhttp
   git commit -m "Import llhttp X.Y.Z from upstream"
   git push origin llhttp-upstream
   ```

   Copy only those files. `build.zig` compiles `llhttp.c`, `api.c` and `http.c` and translates `llhttp.h`. Since 9.5.0 the release also ships `llhttp_sse42.c` and `llhttp_sse42_rename.h`, for a second SSE 4.2 build of the parser. dusty doesn't use them: that path is enabled only with `LLHTTP_SSE42_DISPATCH`, and a build for a CPU with SSE 4.2 already uses those instructions in the regular parser.

3. Merge it into a branch off `main`:

   ```sh
   git switch -c llhttp-X.Y.Z main
   git merge llhttp-upstream
   ```

4. Read the upstream changes (`gh api repos/nodejs/llhttp/compare/vA.B.C...vX.Y.Z` lists the commits, and `git diff HEAD^1 HEAD -- src/llhttp/llhttp.h` shows API changes). Check how they affect `src/parser.zig` and `src/http.zig`, run `./check.sh`, and add a line to `CHANGELOG.md`.

5. Open a PR listing the upstream fixes that matter to dusty. Merge it with a merge commit, not a squash, so `llhttp-upstream` stays an ancestor of `main` and the next import merges cleanly.
