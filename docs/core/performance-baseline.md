# Core and application benchmark baseline

Recorded with `./dev bench` on 2026-12-24 on the Apple Silicon development host
(arm64, macOS 27.3, 16 GiB; Blood 0.0.22, `-O3`), at Blood branch commit
`aebdf4d`. The host was shared with concurrent tasks, so treat this as a
reproducible reference point rather than a regression threshold; re-run the
command locally before comparing.

| Benchmark | Median ns/iter | p95 ns/iter | Peak RSS |
| --- | ---: | ---: | ---: |
| `app.bench_favorites_10k` | 20,247 | 20,746 | 2.3 MiB |
| `vehicoule.bench_playback_position` | 13.64 | 13.86 | 1.7 MiB |
| `vehicoule.bench_playlist_10k` | 201,215 | 209,133 | 5.1 MiB |
| `vehicoule.bench_scale_decode_10k` | 608,505 | 619,802 | 7.4 MiB |
| `vehicoule.bench_scale_encode_10k` | 465,151 | 490,826 | 6.4 MiB |
| `vehicoule.bench_scale_populate_10k` | 919,995 | 959,792 | 5.5 MiB |
| `vehicoule.bench_scale_read_10k` | 226,807 | 235,408 | 5.4 MiB |

Reproduce from the repository root:

```sh
./dev bench
```

The suite prints one row per benchmark (median, p95 and peak RSS) and reports
seven benchmarks at `-O3`. Storage and guest measurements live separately in
[tools/bench/guests](../../tools/bench/guests/README.md) and the storage
measurement notes; queue command comparisons are in
[queue-benchmark.md](queue-benchmark.md).
