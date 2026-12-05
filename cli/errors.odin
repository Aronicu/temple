package temple_cli

import "core:fmt"
import "core:mem"
import "core:strings"

Trace_Kind :: enum {
	Call_Site,
	Extends,
	Embed,
	Import,
}

Trace_Frame :: struct {
	kind: Trace_Kind,
	file: string,
	line: int,
	col:  int,
}

Diagnostic :: struct {
	file:  string,
	line:  int,
	col:   int,
	msg:   string,
	trace: []Trace_Frame,
}

Error_List :: struct {
	items:     [dynamic]Diagnostic,
	allocator: mem.Allocator,
}

error_list_init :: proc(list: ^Error_List, allocator := context.allocator) {
	list.allocator = allocator
	list.items = make([dynamic]Diagnostic, allocator)
}

error_list_destroy :: proc(list: ^Error_List) {
	for item in list.items {
		delete(item.file, list.allocator)
		delete(item.msg, list.allocator)
		for frame in item.trace {
			delete(frame.file, list.allocator)
		}
		delete(item.trace, list.allocator)
	}
	delete(list.items)
}

error_list_add :: proc(
	list: ^Error_List,
	file: string,
	line: int,
	col: int,
	trace: []Trace_Frame,
	msg: string,
	args: ..any,
) {
	if list == nil {
		return
	}

	diag: Diagnostic
	diag.file = strings.clone(file, list.allocator)
	diag.line = line
	diag.col = col
	{
		context.allocator = list.allocator
		diag.msg = fmt.aprintf(msg, ..args)
	}

	if len(trace) > 0 {
		diag.trace = make([]Trace_Frame, len(trace), list.allocator)
		for frame, i in trace {
			diag.trace[i] = Trace_Frame{
				kind = frame.kind,
				file = strings.clone(frame.file, list.allocator),
				line = frame.line,
				col  = frame.col,
			}
		}
	}

	append(&list.items, diag)
}

error_list_print :: proc(list: ^Error_List) {
	for item in list.items {
		if len(item.file) > 0 {
			fmt.eprintf("%s(%i:%i) \x1b[0;31mTemple Error:\x1b[0m %s\n", item.file, item.line, item.col, item.msg)
		} else {
			fmt.eprintf("\x1b[0;31mTemple Error:\x1b[0m %s\n", item.msg)
		}

		#reverse for frame in item.trace {
			label: string
			switch frame.kind {
			case .Call_Site:
				label = "called from"
			case .Extends:
				label = "extended from"
			case .Embed:
				label = "embedded from"
			case .Import:
				label = "imported from"
			}
			fmt.eprintf("  %s %s(%i:%i)\n", label, frame.file, frame.line, frame.col)
		}
	}
}
