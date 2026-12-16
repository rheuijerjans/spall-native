package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// Headless text export, see AGENT_EXPORT.md
// Every file has a fixed maximum number of rows, so output size doesn't grow with the size of the trace

EXPORT_DEFAULT_TOP      :: 40
EXPORT_MAX_TOP          :: 1000
EXPORT_HOTSPOTS         :: 15
EXPORT_EDGES            :: 5
EXPORT_TIMELINE         :: 32
EXPORT_TREE_MIN_PERCENT :: 0.5
EXPORT_SLOW_PER_FUNC    :: 3
EXPORT_NAME_LEN         :: 120
EXPORT_SHORT_NAME_LEN   :: 48

// log2 histogram with 16 steps per power of two, percentiles are within ~3%
EXPORT_HIST_STEPS :: 16
EXPORT_HIST_SIZE  :: 64 * EXPORT_HIST_STEPS

Export_Call :: struct {
	self:   i64,
	total:  i64,
	start:  i64,
	args:   u64,
	thread: i32,
	node:   i32,
}

Export_Func :: struct {
	name: string,
	addr: u64,

	self:     i64,
	total:    i64, // recursive calls are only counted once
	sum:      i64, // every call, for the average
	calls:    i64,
	min_time: i64,
	max_time: i64,
	max_at:   i64,

	on_stack:    int,
	thread_self: i64,
	timeline:    [EXPORT_TIMELINE]i64,
	slow:        [EXPORT_SLOW_PER_FUNC]Export_Call,
	hist:        []u32,
}

Export_Node :: struct {
	parent: i32,
	func:   i32,
	self:   i64,
	total:  i64,
	calls:  i64,
}
Export_Node_Key :: struct {
	parent: i32,
	func:   i32,
}

Export_Thread :: struct {
	name:   string,
	busy:   i64,
	calls:  i64,
	start:  i64,
	end:    i64,
	top:    [3]Export_Share,
}

Export_Share :: struct {
	func: int,
	time: i64,
}

Export_Frame :: struct {
	ev:         ^Event,
	ev_idx:     int,
	func:       i32,
	node:       i32,
	end:        i64,
	child_time: i64,
	last_time:  i64, // everything before this is already in the timeline
}

Export_Edge :: struct {
	func:  i32,
	time:  i64,
	calls: i64,
}

Exporter :: struct {
	trace: ^Trace,
	dir:   string,
	top:   int,

	funcs:     [dynamic]Export_Func,
	name_map:  map[u64]i32,
	addr_map:  map[u64]i32,
	nodes:     [dynamic]Export_Node,
	node_map:  map[Export_Node_Key]i32,
	threads:   [dynamic]Export_Thread,

	by_self:   []int,
	by_total:  []int,

	busy:         i64,
	length:       i64,
	unfinished:   i64,
	bytes:        int,
}

export_trace :: proc(trace: ^Trace, dir: string, top: int) -> bool {
	ex := Exporter{
		trace = trace,
		dir = dir,
		top = top <= 0 ? EXPORT_DEFAULT_TOP : min(top, EXPORT_MAX_TOP),
		length = max(trace.total_max_time - trace.total_min_time, 1),
	}

	if !os.is_directory(dir) {
		if err := os.make_directory_all(dir); err != nil {
			fmt.eprintf("Unable to create export directory %s: %v\n", dir, err)
			return false
		}
	}

	for &process in trace.processes {
		for &thread in process.threads {
			export_walk_thread(&ex, &process, &thread)
		}
	}

	ex.by_self = make([]int, len(ex.funcs))
	ex.by_total = make([]int, len(ex.funcs))
	for i in 0..<len(ex.funcs) {
		ex.by_self[i] = i
		ex.by_total[i] = i
	}
	context.user_ptr = &ex
	slice.sort_by(ex.by_self, proc(a, b: int) -> bool {
		ex := (^Exporter)(context.user_ptr)
		a_val, b_val := ex.funcs[a].self, ex.funcs[b].self
		return a_val == b_val ? a < b : a_val > b_val
	})
	slice.sort_by(ex.by_total, proc(a, b: int) -> bool {
		ex := (^Exporter)(context.user_ptr)
		a_val, b_val := ex.funcs[a].total, ex.funcs[b].total
		return a_val == b_val ? a < b : a_val > b_val
	})

	export_functions(&ex) or_return
	export_call_tree(&ex) or_return
	export_hotspots(&ex) or_return
	export_slow_calls(&ex) or_return
	export_threads(&ex) or_return
	export_timeline(&ex) or_return
	export_summary(&ex) or_return

	fmt.printf("Exported %d bytes to %s, start with summary.md\n", ex.bytes, dir)
	return true
}

/* ---- aggregation ---- */

export_get_func :: proc(ex: ^Exporter, ev: ^Event) -> i32 {
	name_idx := ev.id
	if ev.has_addr {
		if idx, ok := ex.addr_map[ev.id]; ok {
			return idx
		}

		sym_idx, ok := get_function(ex.trace, ev.id)
		if !ok {
			idx := export_add_func(ex, fmt.aprintf("0x%x", ev.id), ev.id)
			ex.addr_map[ev.id] = idx
			return idx
		}
		name_idx = sym_idx
	}

	idx, ok := ex.name_map[name_idx]
	if !ok {
		name := in_getstr(&ex.trace.string_block, name_idx)
		idx = export_add_func(ex, name == "" ? "(unnamed)" : name, ev.has_addr ? ev.id : 0)
		ex.name_map[name_idx] = idx
	}
	if ev.has_addr {
		ex.addr_map[ev.id] = idx
	}
	return idx
}

export_add_func :: proc(ex: ^Exporter, name: string, addr: u64) -> i32 {
	append(&ex.funcs, Export_Func{name = name, addr = addr, min_time = max(i64)})
	return i32(len(ex.funcs) - 1)
}

export_get_node :: proc(ex: ^Exporter, parent, func: i32) -> i32 {
	key := Export_Node_Key{parent, func}
	idx, ok := ex.node_map[key]
	if !ok {
		append(&ex.nodes, Export_Node{parent = parent, func = func})
		idx = i32(len(ex.nodes) - 1)
		ex.node_map[key] = idx
	}
	return idx
}

// spread a slice of self-time over the timeline
export_add_self_span :: proc(ex: ^Exporter, func: i32, start, end: i64) {
	if end <= start {
		return
	}

	f := &ex.funcs[func]
	width := f64(ex.length) / EXPORT_TIMELINE
	cur := start
	bucket := clamp(int(f64(cur) / width), 0, EXPORT_TIMELINE - 1)
	for cur < end {
		bucket_end := end
		if bucket < EXPORT_TIMELINE - 1 {
			bucket_end = min(end, i64(f64(bucket + 1) * width))
		}
		if bucket_end > cur {
			f.timeline[bucket] += bucket_end - cur
			cur = bucket_end
		}
		bucket += 1
	}
}

// Each depth is sorted by start time, so walking all of them side by side visits events in call order.
// This sums up child time itself, rather than trusting ev.self_time, which is only approximate for JSON.
export_walk_thread :: proc(ex: ^Exporter, process: ^Process, thread: ^Thread) {
	if len(thread.depths) == 0 || len(thread.depths[0].events) == 0 {
		return
	}

	origin := ex.trace.total_min_time
	thread_idx := i32(len(ex.threads))
	info := Export_Thread{
		name = strings.clone(fmt.tprintf("%s / %s", get_proc_name(ex.trace, process), get_thread_name(ex.trace, thread))),
		start = thread.depths[0].events[0].timestamp - origin,
	}

	cursors := make([]int, len(thread.depths) + 1)
	defer delete(cursors)
	stack := make([dynamic]Export_Frame)
	defer delete(stack)
	touched := make([dynamic]i32)
	defer delete(touched)

	busy_end: i64 = 0
	for {
		depth := len(stack)

		// is the next event one level down a child of the current one?
		child: ^Event
		if depth < len(thread.depths) && cursors[depth] < len(thread.depths[depth].events) {
			child = &thread.depths[depth].events[cursors[depth]]
			if depth > 0 {
				siblings := thread.depths[depth-1].events[:]
				next := stack[depth-1].ev_idx + 1
				if next < len(siblings) && siblings[next].timestamp <= child.timestamp {
					child = nil
				}
			}
		}

		if child != nil {
			start := child.timestamp - origin
			duration := bound_duration(child, thread.max_time)
			parent_node: i32 = -1
			if depth > 0 {
				parent := &stack[depth-1]
				parent_node = parent.node
				export_add_self_span(ex, parent.func, parent.last_time, min(start, parent.end))
				parent.last_time = max(parent.last_time, start + duration)
				parent.child_time += duration
			} else {
				ex.busy += duration
				info.busy += max(0, start + duration - max(start, busy_end))
				busy_end = max(busy_end, start + duration)
			}
			if child.duration < 0 {
				ex.unfinished += 1
			}

			func := export_get_func(ex, child)
			ex.funcs[func].on_stack += 1
			append(&stack, Export_Frame{
				ev = child,
				ev_idx = cursors[depth],
				func = func,
				node = export_get_node(ex, parent_node, func),
				end = start + duration,
				last_time = start,
			})
			cursors[depth] += 1
			continue
		}

		if depth == 0 {
			break
		}

		frame := pop(&stack)
		start := frame.ev.timestamp - origin
		duration := frame.end - start
		self := max(duration - frame.child_time, 0)
		export_add_self_span(ex, frame.func, frame.last_time, frame.end)

		f := &ex.funcs[frame.func]
		f.on_stack -= 1
		if f.on_stack == 0 {
			f.total += duration
		}
		f.self += self
		f.sum += duration
		f.calls += 1
		f.min_time = min(f.min_time, duration)
		if duration > f.max_time || f.calls == 1 {
			f.max_time = duration
			f.max_at = start
		}
		if f.thread_self == 0 && self > 0 {
			append(&touched, frame.func)
		}
		f.thread_self += self

		call := Export_Call{
			self = self,
			total = duration,
			start = start,
			args = frame.ev.has_addr ? 0 : frame.ev.args,
			thread = thread_idx,
			node = frame.node,
		}
		for &slot in f.slow {
			if call.self > slot.self {
				slot, call = call, slot
			}
		}

		node := &ex.nodes[frame.node]
		node.self += self
		node.total += duration
		node.calls += 1
		info.calls += 1
	}

	info.end = busy_end
	for idx in touched {
		f := &ex.funcs[idx]
		export_push_share(&info.top, Export_Share{int(idx), f.thread_self})
		f.thread_self = 0
	}
	append(&ex.threads, info)
}

export_push_share :: proc(top: ^[3]Export_Share, share: Export_Share) {
	share := share
	for &slot in top {
		if share.time > slot.time {
			slot, share = share, slot
		}
	}
}

export_hist_idx :: proc(duration: i64) -> int {
	if duration < EXPORT_HIST_STEPS {
		return int(max(duration, 0))
	}
	exp := 0
	for v := u64(duration); v >= EXPORT_HIST_STEPS * 2; v >>= 1 {
		exp += 1
	}
	return (exp + 1) * EXPORT_HIST_STEPS + int(u64(duration) >> uint(exp)) - EXPORT_HIST_STEPS
}

// middle of the bucket
export_hist_val :: proc(idx: int) -> i64 {
	if idx < EXPORT_HIST_STEPS {
		return i64(idx)
	}
	exp := uint(idx / EXPORT_HIST_STEPS - 1)
	low := i64(idx % EXPORT_HIST_STEPS + EXPORT_HIST_STEPS) << exp
	return low + ((i64(1) << exp) / 2)
}

export_percentile :: proc(f: ^Export_Func, percent: i64) -> i64 {
	target := max((f.calls * percent + 99) / 100, 1)
	seen: i64 = 0
	for count, idx in f.hist {
		seen += i64(count)
		if seen >= target {
			return clamp(export_hist_val(idx), f.min_time, f.max_time)
		}
	}
	return f.max_time
}

/* ---- formatting ---- */

export_us :: proc(ex: ^Exporter, ticks: i64) -> string {
	us := f64(ticks) * ex.trace.stamp_scale / 1000
	if us >= 1000 {
		return fmt.tprintf("%.0f", us)
	} else if us >= 10 {
		return fmt.tprintf("%.1f", us)
	}
	return fmt.tprintf("%.3f", us)
}

export_percent :: proc(part, whole: i64) -> f64 {
	return whole <= 0 ? 0 : 100 * f64(part) / f64(whole)
}

// keep names on one line, and cut the middle out of long ones
export_clean :: proc(str: string, max_len: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	head := len(str)
	tail := len(str)
	if len(str) > max_len {
		head = max_len * 2 / 3
		tail = len(str) - (max_len - head - 3)
		for head > 0 && continuation_byte(str[head]) { head -= 1 }
		for tail < len(str) && continuation_byte(str[tail]) { tail += 1 }
	}
	for i := 0; i < len(str); i += 1 {
		if i == head {
			strings.write_string(&b, "...")
			i = tail
			if i >= len(str) { break }
		}
		strings.write_byte(&b, str[i] < ' ' ? ' ' : str[i])
	}
	return strings.to_string(b)
}

export_func_name :: proc(ex: ^Exporter, #any_int func: int, max_len := EXPORT_NAME_LEN) -> string {
	return export_clean(ex.funcs[func].name, max_len)
}

export_shares :: proc(ex: ^Exporter, top: [3]Export_Share, whole: i64) -> string {
	b := strings.builder_make(context.temp_allocator)
	for share, i in top {
		if share.time <= 0 { break }
		if i > 0 { strings.write_string(&b, "; ") }
		fmt.sbprintf(&b, "%s %.0f%%", export_func_name(ex, share.func, EXPORT_SHORT_NAME_LEN), export_percent(share.time, whole))
	}
	return strings.to_string(b)
}

export_write :: proc(ex: ^Exporter, name: string, b: ^strings.Builder) -> bool {
	path, _ := os.join_path({ex.dir, name}, context.temp_allocator)
	if err := os.write_entire_file(path, strings.to_string(b^)); err != nil {
		fmt.eprintf("Unable to write %s: %v\n", path, err)
		return false
	}
	ex.bytes += len(b.buf)
	strings.builder_destroy(b)
	free_all(context.temp_allocator)
	return true
}

/* ---- files ---- */

export_functions :: proc(ex: ^Exporter) -> bool {
	// the top functions by self time, plus the biggest by total time that aren't in there already
	rows := make([dynamic]int)
	defer delete(rows)
	append(&rows, ..ex.by_self[:min(ex.top, len(ex.by_self))])
	for idx in ex.by_total[:min(ex.top / 2, len(ex.by_total))] {
		if !slice.contains(rows[:], idx) {
			append(&rows, idx)
		}
	}

	for idx in rows {
		ex.funcs[idx].hist = make([]u32, EXPORT_HIST_SIZE)
	}
	for &process in ex.trace.processes {
		for &thread in process.threads {
			for &depth in thread.depths {
				for &ev in depth.events {
					f := &ex.funcs[export_get_func(ex, &ev)]
					if f.hist != nil {
						f.hist[export_hist_idx(bound_duration(&ev, thread.max_time))] += 1
					}
				}
			}
		}
	}

	b := strings.builder_make()
	fmt.sbprintf(&b, "self%%\tself_us\ttotal_us\tcalls\tavg_us\tp50_us\tp99_us\tmax_us\tmax_at_us\tname\n")
	for idx in rows {
		f := &ex.funcs[idx]
		fmt.sbprintf(&b, "%.2f\t%s\t%s\t%d\t", export_percent(f.self, ex.busy), export_us(ex, f.self), export_us(ex, f.total), f.calls)

		fmt.sbprintf(&b, "%s\t%s\t%s\t%s\t%s\t%s", export_us(ex, f.sum / f.calls), export_us(ex, export_percentile(f, 50)), export_us(ex, export_percentile(f, 99)), export_us(ex, f.max_time), export_us(ex, f.max_at), export_func_name(ex, idx))

		if f.addr != 0 {
			if file, line, ok := get_line_info(ex.trace, f.addr); ok {
				fmt.sbprintf(&b, " [%s:%d]", file, line)
			}
		}
		strings.write_byte(&b, '\n')
	}

	if rest := len(ex.funcs) - len(rows); rest > 0 {
		shown: i64 = 0
		for idx in rows { shown += ex.funcs[idx].self }
		fmt.sbprintf(&b, "# %d more functions not shown, together %.2f%% self\n", rest, export_percent(ex.busy - shown, ex.busy))
	}
	return export_write(ex, "functions.tsv", &b)
}

export_call_tree :: proc(ex: ^Exporter) -> bool {
	// A parent is at least as big as its children and is created before them,
	// so a cut of the biggest nodes never orphans one
	order := make([]i32, len(ex.nodes))
	defer delete(order)
	for _, i in ex.nodes { order[i] = i32(i) }
	context.user_ptr = ex
	slice.sort_by(order, proc(a, b: i32) -> bool {
		ex := (^Exporter)(context.user_ptr)
		a_val, b_val := ex.nodes[a].total, ex.nodes[b].total
		return a_val == b_val ? a < b : a_val > b_val
	})

	count := 0
	for idx in order {
		if count >= ex.top * 3 || export_percent(ex.nodes[idx].total, ex.busy) < EXPORT_TREE_MIN_PERCENT {
			break
		}
		count += 1
	}

	print_nodes :: proc(ex: ^Exporter, b: ^strings.Builder, shown: []i32, parent: i32, depth: int) {
		for idx in shown {
			node := ex.nodes[idx]
			if node.parent != parent {
				continue
			}
			fmt.sbprintf(b, "%.1f\t%.1f\t%s\t%d\t%d\t", export_percent(node.total, ex.busy), export_percent(node.self, ex.busy), export_us(ex, node.total), node.calls, depth)
			for _ in 0..<min(depth, 30) { strings.write_byte(b, ' ') }
			fmt.sbprintf(b, "%s\n", export_func_name(ex, node.func))
			print_nodes(ex, b, shown, idx, depth + 1)
		}
	}

	b := strings.builder_make()
	fmt.sbprintf(&b, "total%%\tself%%\ttotal_us\tcalls\tdepth\tname\n")
	print_nodes(ex, &b, order[:count], -1, 0)
	fmt.sbprintf(&b, "# showing %d of %d call paths, paths under %.1f%% are never shown\n", count, len(ex.nodes), EXPORT_TREE_MIN_PERCENT)
	return export_write(ex, "call_tree.tsv", &b)
}

export_hotspots :: proc(ex: ^Exporter) -> bool {
	count := min(EXPORT_HOTSPOTS, ex.top, len(ex.by_self))
	slots := make(map[i32]int)
	defer delete(slots)
	for i in 0..<count { slots[i32(ex.by_self[i])] = i }

	callers := make([]map[i32]Export_Edge, count)
	callees := make([]map[i32]Export_Edge, count)
	defer delete(callers)
	defer delete(callees)

	add_edge :: proc(edges: ^map[i32]Export_Edge, func: i32, time, calls: i64) {
		edge := edges[func]
		edge.func = func
		edge.time += time
		edge.calls += calls
		edges[func] = edge
	}
	for node in ex.nodes {
		parent := node.parent >= 0 ? ex.nodes[node.parent].func : -1
		if slot, ok := slots[node.func]; ok {
			add_edge(&callers[slot], parent, node.self, node.calls)
		}
		if slot, ok := slots[parent]; ok && parent >= 0 {
			add_edge(&callees[slot], node.func, node.total, node.calls)
		}
	}

	print_edges :: proc(ex: ^Exporter, b: ^strings.Builder, label: string, unit: string, edges: map[i32]Export_Edge) {
		list := make([dynamic]Export_Edge, context.temp_allocator)
		for _, edge in edges { append(&list, edge) }
		slice.sort_by(list[:], proc(a, b: Export_Edge) -> bool {
			return a.time == b.time ? a.func < b.func : a.time > b.time
		})
		for edge, i in list {
			if i == EXPORT_EDGES {
				fmt.sbprintf(b, "  %s (%d more)\n", label, len(list) - i)
				break
			}
			name := edge.func < 0 ? "(thread root)" : export_func_name(ex, edge.func)
			fmt.sbprintf(b, "  %s %s=%s calls=%d %s\n", label, unit, export_us(ex, edge.time), edge.calls, name)
		}
	}

	b := strings.builder_make()
	for i in 0..<count {
		idx := ex.by_self[i]
		f := &ex.funcs[idx]
		fmt.sbprintf(&b, "%d. %s\n  self=%.2f%% self_us=%s total_us=%s calls=%d\n", i + 1, export_func_name(ex, idx), export_percent(f.self, ex.busy), export_us(ex, f.self), export_us(ex, f.total), f.calls)
		print_edges(ex, &b, "<-", "self_us", callers[i])
		print_edges(ex, &b, "->", "total_us", callees[i])
	}
	return export_write(ex, "hotspots.txt", &b)
}

export_slow_calls :: proc(ex: ^Exporter) -> bool {
	calls := make([dynamic]Export_Call)
	defer delete(calls)
	for f in ex.funcs {
		for call in f.slow {
			if call.self > 0 { append(&calls, call) }
		}
	}
	slice.sort_by(calls[:], proc(a, b: Export_Call) -> bool {
		if a.self != b.self { return a.self > b.self }
		return a.start == b.start ? a.node < b.node : a.start < b.start
	})

	b := strings.builder_make()
	fmt.sbprintf(&b, "self_us\ttotal_us\tstart_us\tthread\tname\targs\tcalled_from\n")
	for call in calls[:min(ex.top, len(calls))] {
		node := ex.nodes[call.node]
		args := call.args > 0 ? in_getstr(&ex.trace.string_block, call.args) : ""
		fmt.sbprintf(&b, "%s\t%s\t%s\t%d\t%s\t%s\t", export_us(ex, call.self), export_us(ex, call.total), export_us(ex, call.start), call.thread, export_func_name(ex, node.func), export_clean(args, EXPORT_NAME_LEN))

		// nearest caller first
		parent := node.parent
		for i := 0; parent >= 0; i += 1 {
			if i > 0 { strings.write_string(&b, " < ") }
			if i == 3 {
				strings.write_string(&b, "...")
				break
			}
			strings.write_string(&b, export_func_name(ex, ex.nodes[parent].func, EXPORT_SHORT_NAME_LEN))
			parent = ex.nodes[parent].parent
		}
		strings.write_byte(&b, '\n')
	}
	return export_write(ex, "slow_calls.tsv", &b)
}

export_threads :: proc(ex: ^Exporter) -> bool {
	order := make([]int, len(ex.threads))
	defer delete(order)
	for _, i in ex.threads { order[i] = i }
	context.user_ptr = ex
	slice.sort_by(order, proc(a, b: int) -> bool {
		ex := (^Exporter)(context.user_ptr)
		a_val, b_val := ex.threads[a].busy, ex.threads[b].busy
		return a_val == b_val ? a < b : a_val > b_val
	})

	b := strings.builder_make()
	fmt.sbprintf(&b, "thread\tbusy%%\tbusy_us\tstart_us\tend_us\tcalls\tname\ttop_self\n")
	count := min(ex.top, len(order))
	for idx in order[:count] {
		info := ex.threads[idx]
		fmt.sbprintf(&b, "%d\t%.1f\t%s\t%s\t%s\t%d\t%s\t%s\n", idx, export_percent(info.busy, ex.length), export_us(ex, info.busy), export_us(ex, info.start), export_us(ex, info.end), info.calls, export_clean(info.name, EXPORT_NAME_LEN), export_shares(ex, info.top, info.busy))
	}
	if count < len(order) {
		fmt.sbprintf(&b, "# %d less busy threads not shown\n", len(order) - count)
	}
	return export_write(ex, "threads.tsv", &b)
}

export_timeline :: proc(ex: ^Exporter) -> bool {
	b := strings.builder_make()
	fmt.sbprintf(&b, "start_us\tactive_threads\ttop_self\n")
	width := f64(ex.length) / EXPORT_TIMELINE
	for i in 0..<EXPORT_TIMELINE {
		top: [3]Export_Share
		busy: i64 = 0
		for &f, idx in ex.funcs {
			busy += f.timeline[i]
			export_push_share(&top, Export_Share{idx, f.timeline[i]})
		}
		fmt.sbprintf(&b, "%s\t%.2f\t%s\n", export_us(ex, i64(f64(i) * width)), f64(busy) / width, export_shares(ex, top, busy))
	}
	return export_write(ex, "timeline.tsv", &b)
}

export_summary :: proc(ex: ^Exporter) -> bool {
	trace := ex.trace
	b := strings.builder_make()

	fmt.sbprintf(&b, "# Spall trace: %s\n\n", trace.base_name)
	fmt.sbprintf(&b, "- length: %s us\n", export_us(ex, ex.length))
	fmt.sbprintf(&b, "- busy time, summed over threads: %s us\n", export_us(ex, ex.busy))
	fmt.sbprintf(&b, "- average active threads: %.2f of %d\n", f64(ex.busy) / f64(ex.length), len(ex.threads))
	fmt.sbprintf(&b, "- calls: %d, distinct functions: %d\n", trace.event_count, len(ex.funcs))
	if trace.instant_count > 0 {
		fmt.sbprintf(&b, "- instant events (not exported): %d\n", trace.instant_count)
	}
	if ex.unfinished > 0 {
		fmt.sbprintf(&b, "- calls that never ended: %d, counted as running until their thread's last event\n", ex.unfinished)
	}
	if trace.error_message != "" {
		fmt.sbprintf(&b, "- WARNING: %s\n", trace.error_message)
	}

	fmt.sbprintf(&b, "\n## Top functions by self time\n\nself%% | self_us | calls | name\n")
	for idx in ex.by_self[:min(10, len(ex.by_self))] {
		f := &ex.funcs[idx]
		fmt.sbprintf(&b, "%.1f | %s | %d | %s\n", export_percent(f.self, ex.busy), export_us(ex, f.self), f.calls, export_func_name(ex, idx))
	}

	// things worth a closer look
	hints := 0
	hint :: proc(b: ^strings.Builder, hints: ^int, msg: string) {
		if hints^ == 0 { strings.write_string(b, "\n## Worth checking\n\n") }
		fmt.sbprintf(b, "- %s\n", msg)
		hints^ += 1
	}
	for idx in ex.by_self[:min(ex.top, len(ex.by_self))] {
		if hints >= 8 { break }
		f := &ex.funcs[idx]
		share := export_percent(f.self, ex.busy)
		if share < 1 { break }

		name := export_func_name(ex, idx)
		avg_self_ns := f64(f.self) * trace.stamp_scale / f64(f.calls)
		slowest := f.slow[0].self
		if f.calls >= 10 && f64(slowest) > 10 * f64(f.self) / f64(f.calls) && export_percent(slowest, f.self) >= 10 {
			hint(&b, &hints, fmt.tprintf("outlier: one call to %s is %.0f%% of its self time (%d calls), at start_us=%s", name, export_percent(slowest, f.self), f.calls, export_us(ex, f.slow[0].start)))
		}
		if f.calls >= 10000 && avg_self_ns < 100 {
			hint(&b, &hints, fmt.tprintf("tiny calls: %s has %d calls at %.0f ns self each, so tracing overhead may inflate it", name, f.calls, avg_self_ns))
		}
	}

	fmt.sbprintf(&b, `
## Files

- functions.tsv: cost and call duration spread per function
- hotspots.txt: callers (<-) and callees (->) of the top functions by self time
- call_tree.tsv: merged call tree over all threads, biggest paths only
- slow_calls.tsv: slowest single calls by self time, at most %d per function
- threads.tsv: how busy each thread is, and with what
- timeline.tsv: the trace cut in %d equal parts, with the top functions in each

self = time in the function itself, total = including callees. Percentages are of busy time,
except busy%% in threads.tsv, which is of the trace length. start_us counts from the trace start.
Times are wall clock, so functions that sleep or wait on locks or IO also show up as busy.
`, EXPORT_SLOW_PER_FUNC, EXPORT_TIMELINE)
	return export_write(ex, "summary.md", &b)
}
