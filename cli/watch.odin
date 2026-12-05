package temple_cli

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"

File_Stamp :: struct {
	mod_ns: i64,
	size:   i64,
}

Watch_Snapshot :: struct {
	files:     map[string]File_Stamp,
	allocator: mem.Allocator,
}

watch_snapshot_destroy :: proc(snap: ^Watch_Snapshot) {
	for k in snap.files {
		delete(k, snap.allocator)
	}
	delete(snap.files)
}

collect_watch_snapshot :: proc(
	cfg: CLI_Config,
	extra_files: []string,
	allocator := context.allocator,
) -> (
	snap: Watch_Snapshot,
) {
	snap.allocator = allocator
	snap.files = make(map[string]File_Stamp, allocator)

	abs_root, root_err := os.get_absolute_path(cfg.root, context.temp_allocator)
	if root_err == nil {
		w := os.walker_create(abs_root)
		defer os.walker_destroy(&w)

		for info in os.walker_walk(&w) {
			if info.type == .Directory {
				if info.name == ".git" || info.name == "node_modules" {
					os.walker_skip_dir(&w)
				}
				continue
			}

			if info.type != .Regular {
				continue
			}

			if len(cfg.output_file_abs) > 0 && paths_equal(info.fullpath, cfg.output_file_abs) {
				continue
			}

			is_odin := strings.has_suffix(info.name, ".odin")
			is_temple := strings.contains(info.name, ".temple")
			if !is_odin && !is_temple {
				continue
			}

			key := normalize_file_key(info.fullpath, context.temp_allocator)
			if !(key in snap.files) {
				snap.files[strings.clone(key, allocator)] = File_Stamp{
					mod_ns = info.modification_time._nsec,
					size   = info.size,
				}
			}
		}
	}

	for path in extra_files {
		key := normalize_file_key(path, context.temp_allocator)
		if key in snap.files {
			continue
		}
		info, serr := os.stat(path, context.temp_allocator)
		if serr != nil {
			snap.files[strings.clone(key, allocator)] = File_Stamp{mod_ns = -1, size = -1}
		} else {
			snap.files[strings.clone(key, allocator)] = File_Stamp{
				mod_ns = info.modification_time._nsec,
				size   = info.size,
			}
		}
	}

	return
}

snapshots_equal :: proc(a, b: ^Watch_Snapshot) -> bool {
	if len(a.files) != len(b.files) {
		return false
	}
	for k, va in a.files {
		vb, ok := b.files[k]
		if !ok {
			return false
		}
		if va.mod_ns != vb.mod_ns || va.size != vb.size {
			return false
		}
	}
	return true
}

run_watch :: proc(cfg: CLI_Config) {
	fmt.printf("watching %q -> %q (poll %ims)\n", cfg.root, cfg.output_file_abs, cfg.poll_ms)

	watched_files, _ := run_once(cfg)
	last_snap := collect_watch_snapshot(cfg, watched_files[:])
	free_all(context.temp_allocator)

	for {
		time.sleep(time.Duration(cfg.poll_ms) * time.Millisecond)

		curr_snap := collect_watch_snapshot(cfg, watched_files[:])
		if !snapshots_equal(&last_snap, &curr_snap) {
			watch_snapshot_destroy(&last_snap)
			watch_snapshot_destroy(&curr_snap)

			for p in watched_files {
				delete(p)
			}
			delete(watched_files)

			start := time.now()
			watched_files, _ = run_once(cfg)
			elapsed_ms := time.duration_milliseconds(time.since(start))
			fmt.printf("rebuild finished in %.1fms\n", elapsed_ms)

			last_snap = collect_watch_snapshot(cfg, watched_files[:])
		} else {
			watch_snapshot_destroy(&curr_snap)
		}

		free_all(context.temp_allocator)
	}
}
