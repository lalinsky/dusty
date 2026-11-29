# Arena benchmarks

Benchmarks behind `src/Arena.zig`: what it costs and saves next to
`std.heap.ArenaAllocator`, a plain single-threaded bump arena (`src/Bump.zig`)
and the first version of the hole-reusing arena (`src/OldHoleArena.zig`, kept
for comparison only).

They are a separate build root, so nothing here is built or tested with Dusty.

## Building

    cd bench/arena
    zig build -Doptimize=ReleaseFast

Binaries land in `zig-out/bin`. Linux only (timing and RSS use Linux syscalls).

| Binary | Needs | What it measures |
|---|---|---|
| `requests` | | A handler that calls three backends and builds a response, with the scratch memory of each call taken from the request arena, a sub-arena from the backing allocator, or a sub-arena nested in the request arena. Compares `smp_allocator` and libc as the backing allocator. |
| `json` | | `std.json` parsing of 80 KB, 2 MB and 20 MB documents into structs and into `std.json.Value`. |
| `pg` | `-Dpg=true`, Zig 0.17, a Postgres in `DATABASE_URL` | pg.zig queries with rows mapped into the request arena, and `req.json` on bodies read the way Dusty reads them. Arenas are set up and reset like the request pool's. |
| `mimalloc` | `-Dmimalloc=<path to a mimalloc checkout>` | mimalloc as the backing allocator, and a mimalloc heap used as the arena. One scenario and variant per process, so peak RSS can be compared: `mimalloc <app\|app_sub\|json_struct\|json_value> <std_smp\|std_mi\|bump_mi\|hole_new_smp\|hole_new_mi\|hole_old_smp\|hole_old_mi\|mi_heap>`. |

pg.zig's dependencies need Zig 0.17 to build. If pg.zig is already in your
package cache, build this directory with 0.17 too.

## What they showed

From single runs on a two-core cloud machine, built with Zig 0.17.1. Timings
moved by 10% or more between runs, and the same code built with Zig 0.16 ran
the `requests` benchmark at about half the speed, so compare within one run.

- **CPU.** `std.heap.ArenaAllocator` is thread-safe since 0.16, which costs
  about 10 ns per allocation: 35 us for the `requests` workload against 18 us
  for any single-threaded arena (bump, either hole arena, or the 0.15 std
  arena). Reusing holes adds nothing measurable on top of a bump arena. In a
  handler that waits on Postgres the difference disappears (1.2 to 1.4 ms per
  query with any arena).
- **Memory.** Reusing freed chunks matters when lists and hash maps grow
  between smaller allocations. Parsing JSON into `std.json.Value`, the std
  arena takes 2.3 to 3.8 times what the result needs and the hole arenas 1.05
  to 2.2 times. For a query of 2,000 rows a pooled arena kept 1,049 KB (std),
  694 KB (old) and 721 KB (`Arena`). Small requests are the same with all of
  them.
- **Sub-arenas.** Creating an arena per backend call costs twice the time on
  `smp_allocator`, which maps and unmaps anything over 32 KiB, and next to
  nothing on glibc or mimalloc. Nesting sub-arenas in a std arena is the worst
  option: the parent keeps every buffer the child gave back.
- **mimalloc.** As the backing allocator with `Arena` on top it was fastest
  or tied in every case and had the lowest peak RSS of the mimalloc setups
  (21 MB for the 2 MB `Value` parse, against 46 MB with a bump arena). A
  mimalloc heap used as the arena itself was slower than the std arena on the
  `requests` workload (47 us against 35 us).
- **Retain limit.** With `retain_with_limit`, a request that needs a little
  more than the kept buffer can get a new one sized past the limit, which is
  then freed at every reset: 1.8 MB peak and one allocation per request for
  the x4 `requests` case. `Arena.buffer_limit` caps the growth.
