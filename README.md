# Spall Native

Spall is a fast, portable profiler: it shows performance traces as an interactive flame graph.

This is a fork of [Spall Native](https://github.com/colrdavidson/spall-native), created by [Colin Davidson](https://github.com/colrdavidson).
All credit for Spall goes to Colin and the original contributors. This fork adds a text export, so AI agents can analyse traces too.

## Usage

```
spall                               open the UI
spall <trace>                       open the UI with a trace loaded
spall <trace> --export=<directory>  write the trace as text files, without the UI
```

Without any arguments, Spall runs the UI.

## Text export for AI agents

Turns a trace into a few small text files for finding performance bottlenecks. No window is opened.

```
spall <trace> --export=<directory> [--export-top=<rows>]
```

It reads every format Spall can open. The directory is created if needed, and files from an earlier export are overwritten.
The exit code is 0 on success and 1 on failure, with the reason on stderr.

### Files

Read `summary.md` first, then only the files you need.

| File | Use it to find |
|---|---|
| `summary.md` | Trace length, top 10 functions, outliers worth checking |
| `functions.tsv` | The most expensive functions: self and total time, calls, avg/p50/p99/max |
| `hotspots.txt` | Who calls the top 15 functions, and what they call |
| `call_tree.tsv` | Where time goes from the top down, merged over all threads |
| `slow_calls.tsv` | The slowest single calls, with arguments, start time and callers |
| `threads.tsv` | Idle or overloaded threads |
| `timeline.tsv` | Phases and spikes: the trace in 32 equal parts |

### Reading the numbers

- Times are in microseconds. Start times count from the start of the trace.
- **self** is time in the function itself, **total** includes everything it calls. Recursive calls count once in a function's total.
- Percentages are of busy time summed over all threads, except `busy%` in `threads.tsv`, which is of the trace length.
- p50 and p99 are accurate to about 3%.
- Times are wall clock: a function that sleeps or waits on a lock or IO looks busy.
- Long names are cut in the middle with `...`.

### Output size

Row counts are fixed, so size doesn't grow with the trace: usually 10-50 KB in total.
`--export-top` (default 40, max 1000) sets the rows per file; `call_tree.tsv` gets three times as many.

### Symbols

Auto-traces need the traced executable and its debug info for function names and source lines.
If they moved, use `--exe-path=<exe>` and `--pdb-path=<pdb>`.

## License

MIT, Copyright (c) 2026 Colin Davidson. See [LICENSE](LICENSE).
