package generate

import "core:flags"
import "core:fmt"
import "core:os"
import fp "core:path/filepath"

Options :: struct {
	path:         string `args:"pos=0,required" usage:"Path to scan (file or directory)"`,
	output:       string `args:"name=o" usage:"Output file path"`,
	package_name: string `args:"name=p" usage:"Package name for generated code"`,
	recursive:    bool `args:"name=r" usage:"Scan directories recursively"`,
	verbose:      bool `args:"name=v" usage:"Verbose output"`,
}

absolute_dir :: proc(
	dir: string,
	allocator := context.allocator,
) -> (
	abs: string,
	ok: bool,
) {
	if fp.is_abs(dir) {
		cleaned, _ := fp.clean(dir, allocator)
		return cleaned, true
	}

	working_dir, wd_err := os.get_working_directory(allocator)
	if wd_err != nil {
		return dir, false
	}

	joined, _ := fp.join({working_dir, dir}, allocator)
	cleaned, _ := fp.clean(joined, allocator)
	return cleaned, true
}

skipped_field_warnings :: proc(
	structs: []Struct_Info,
	allocator := context.allocator,
) -> [dynamic]string {
	warnings := make([dynamic]string, allocator)
	for s in structs {
		for f in s.fields {
			skipped := f.type_kind == .Unknown
			reason := "is not supported"
			if !skipped && s.is_tuple && !is_primitive_kind(f.type_kind) {
				skipped = true
				reason = "is not supported in a tuple struct"
			}
			if !skipped {
				continue
			}
			type_desc := f.type_text != "" ? f.type_text : "its type"
			append(
				&warnings,
				fmt.aprintf(
					"%s.%s skipped: %s %s",
					s.name,
					f.odin_name,
					type_desc,
					reason,
					allocator = allocator,
				),
			)
		}
	}
	return warnings
}

main :: proc() {
	opts: Options
	opts.output = "gen/ojson.gen.odin"
	opts.package_name = "gen"
	flags.parse_or_exit(&opts, os.args, .Unix)

	if opts.verbose {
		fmt.printfln("Scanning: %s", opts.path)
		fmt.printfln("Output: %s", opts.output)
		fmt.printfln("Package: %s", opts.package_name)
		fmt.printfln("Recursive: %v", opts.recursive)
	}

	files, scan_ok := find_odin_files(opts.path, opts.recursive)
	if !scan_ok {
		fmt.eprintfln("Error: Could not scan path: %s", opts.path)
		os.exit(1)
	}

	if len(files) == 0 {
		fmt.eprintln("No .odin files found")
		os.exit(0)
	}

	if opts.verbose {
		fmt.printfln("Found %d file(s):", len(files))
		for file in files {
			fmt.printfln("  %s", file)
		}
	}

	all_structs := make([dynamic]Struct_Info)
	output_dir := fp.dir(opts.output)
	abs_output_dir, abs_ok := absolute_dir(output_dir)
	if !abs_ok {
		fmt.eprintfln(
			"Error: Could not resolve output directory: %s",
			output_dir,
		)
		os.exit(1)
	}

	g_constants = make(map[string]int, allocator = context.allocator)
	defer delete(g_constants)

	named_types := Named_Types {
		enums     = make(map[string]bool, allocator = context.allocator),
		distincts = make(map[string]string, allocator = context.allocator),
	}
	defer delete(named_types.enums)
	defer delete(named_types.distincts)

	for file in files {
		collect_file_declarations(file, &named_types)
	}

	if opts.verbose && len(g_constants) > 0 {
		fmt.printfln("Found %d constant(s)", len(g_constants))
	}

	all_parsed_structs := make(
		map[string]Struct_Info,
		allocator = context.allocator,
	)
	defer delete(all_parsed_structs)

	all_unions := make([dynamic]Union_Info, allocator = context.allocator)
	defer delete(all_unions)

	for file in files {
		structs, unions, pkg_name, parse_ok := parse_file(file)
		if !parse_ok {
			if opts.verbose {
				fmt.eprintfln("Warning: Could not parse: %s", file)
			}
			continue
		}

		abs_file, _ := fp.abs(file, context.allocator)
		source_dir := fp.dir(abs_file)

		for &info in structs {
			info.source_file = file
			info.source_package = pkg_name
			info.source_dir = source_dir
			all_parsed_structs[info.name] = info
			if !info.is_tuple && len(info.fields) > 0 {
				if opts.verbose {
					fmt.printfln(
						"  Found struct: %s (%d fields) in package %s",
						info.name,
						len(info.fields),
						info.source_package,
					)
				}
				append(&all_structs, info)
			}
		}

		for &info in unions {
			info.source_file = file
			info.source_package = pkg_name
			info.source_dir = source_dir
			append(&all_unions, info)
		}
	}

	added_deps := make(map[string]bool, allocator = context.allocator)
	defer delete(added_deps)

	for info in all_structs {
		for field in info.fields {
			dep_name :=
				field.element_type != "" ? field.element_type : field.type_name
			if dep_name == "" {
				continue
			}
			if dep_info, found := all_parsed_structs[dep_name]; found {
				if dep_info.is_tuple && !added_deps[dep_name] {
					added_deps[dep_name] = true
					if opts.verbose {
						fmt.printfln(
							"  Adding dependency struct: %s (tuple) in package %s",
							dep_info.name,
							dep_info.source_package,
						)
					}
					append(&all_structs, dep_info)
				}
			}
		}
	}

	resolve_named_types(all_structs[:], named_types)
	resolve_unions(&all_unions, all_structs[:])

	for warning in skipped_field_warnings(all_structs[:]) {
		fmt.eprintfln("Warning: %s", warning)
	}

	if len(all_structs) == 0 && len(all_unions) == 0 {
		fmt.eprintln("No structs or unions with json tags found")
		os.exit(0)
	}

	if opts.verbose {
		fmt.printfln("Total structs found: %d", len(all_structs))
		fmt.printfln("Total unions found: %d", len(all_unions))
	}

	exe_path := os.args[0]
	exe_dir := fp.dir(exe_path)
	ojson_root := fp.dir(exe_dir)
	ojson_jsonimpl, _ := fp.join({ojson_root, "jsonimpl"}, context.allocator)

	abs_ojson, _ := fp.abs(ojson_jsonimpl, context.allocator)
	ojson_import, _ := fp.rel(abs_output_dir, abs_ojson)

	if opts.verbose {
		fmt.printfln("Generator exe: %s", exe_path)
		fmt.printfln("Ojson jsonimpl: %s", abs_ojson)
		fmt.printfln("Ojson import: %s", ojson_import)
	}

	code := generate_code(
		all_structs[:],
		all_unions[:],
		opts.package_name,
		abs_output_dir,
		ojson_import,
	)

	if output_dir != "" && output_dir != "." {
		os.make_directory_all(output_dir)
	}

	write_err := os.write_entire_file(opts.output, transmute([]byte)code)
	if write_err != nil {
		fmt.eprintfln("Error: Could not write output file: %s", opts.output)
		os.exit(1)
	}

	fmt.printfln(
		"Generated %s with %d unmarshal procedures",
		opts.output,
		len(all_structs),
	)
}
