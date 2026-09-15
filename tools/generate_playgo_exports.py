#!/usr/bin/env python3
"""Generate the NID names and import providers for the payload-SDK PRX link.

The Prospero linker reads the .pemd and hashes export names into NIDs itself.
lld cannot, so the same job is done here, before the link: every export is
renamed to its suffixed NID with objcopy, and every import is satisfied by a
generated stub shared object whose symbols carry the importing NID names.

See tools/playgo_prx_meta.py for the id arithmetic this relies on.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import make_playgo_libc_internal_stub as libc_stub
from playgo_prx_meta import ModuleMeta, name_to_nid, parse_pemd

# Provided by the linker script (ps5/prx/prx.script), so they are undefined in
# the combined object and must never be mistaken for firmware imports.
SCRIPT_PROVIDED = {
    "__CTOR_LIST__",
    "__CTOR_END__",
    "__DTOR_LIST__",
    "__DTOR_END__",
    "__start__Zpreinit_array",
    "__stop__Zpreinit_array",
}

# The module entry points. The CRT tests them for NULL, so an absent one must
# stay unresolved rather than become an import of a firmware library that does
# not export it. ps5/crt declares them hidden so it does not reach .dynsym.
WEAK_OPTIONAL = {
    "module_start",
    "module_stop",
}

CRT_PROVIDED = {"__dso_handle"}


def _libc_symbol_names() -> frozenset[str]:
    """The libc imports, taken from the stub-library generator rather than
    listed a second time here.

    That file already decides which libc functions this module may call: the
    Windows route links against the .a it emits, so a name missing from it
    fails that build outright. Re-listing them here would let the two drift,
    and the symptom of a stale copy is a silent misfiling, not an error."""
    stubs = getattr(libc_stub, "STUBS", None)
    stub = stubs["libcinternal"] if stubs else getattr(
        libc_stub, "STUB_LIBC_INTERNAL", None
    ) or libc_stub.STUB
    return frozenset(name for name, _type in stub["symbols"])


# Compiler-emitted references that no source line asks for, so they are not in
# any stub list, plus the SDK names for the same. Classification is by explicit
# membership and not by an "everything else is libc" fallback, because the cost
# of guessing wrong is silent: an import filed under the wrong library still
# links, and only fails when the loader cannot find that NID in that library.
KERNEL_IMPORTS = {
    "__error",
    "__stack_chk_fail",
    "__stack_chk_guard",
}

# Each one checked against the firmware NID table, not inferred from the name.
# Need_sceLibcInternal is the CRT's dependency marker rather than a call, but
# libSceLibcInternal genuinely exports it (NID ZT4ODD2Ts9o, since 1.00).
EXTRA_LIBC_IMPORTS = {
    "Need_sceLibcInternal",
    "__cxa_atexit",
    "fread",
    "vsnprintf",
}

# Naming is load-bearing for these three only: every firmware export beginning
# with the prefix belongs to the library named beside it.
PREFIX_MODULES = (
    ("_ZN4IPMI", "libSceIpmi"),
    ("sceSystemService", "libSceSystemService"),
    ("sceKernel", "libkernel"),
    ("scePthread", "libkernel"),
)


def classify(name: str) -> str:
    """Return the importing module name for one undefined symbol."""
    for prefix, module in PREFIX_MODULES:
        if name.startswith(prefix):
            return module
    if name in KERNEL_IMPORTS:
        return "libkernel"
    if name in _libc_symbol_names() or name in EXTRA_LIBC_IMPORTS:
        return "libSceLibcInternal"
    raise ValueError(
        f"unclassified PRX import {name!r}. If it is a libc call, add it to "
        f"the stub list in make_playgo_libc_internal_stub.py so both routes "
        f"see it; otherwise add it to KERNEL_IMPORTS in "
        f"{Path(__file__).name} -- do not guess, check which firmware library "
        f"actually exports the NID."
    )


def read_undefined(path: Path) -> list[str]:
    names = {line.strip() for line in path.read_text().splitlines() if line.strip()}
    return sorted(names - SCRIPT_PROVIDED - WEAK_OPTIONAL - CRT_PROVIDED)


def render_rename_map(renames: list[tuple[str, str]]) -> str:
    return "".join(f'"--redefine-sym={old}={new}"\n' for old, new in renames)


def render_response(symbols: list[str]) -> str:
    return "".join(f'"--export-dynamic-symbol={s}"\n' for s in symbols)


def render_version_script(symbols: list[str]) -> str:
    body = "".join(f'    "{s}";\n' for s in symbols)
    return "{\n  global:\n" + body + "  local: *;\n};\n"


def render_alias_list(aliases: list[tuple[str, str]]) -> str:
    """A C name listed under two .pemd libraries is ONE function exported
    twice. objcopy can rename the definition only once, so every further
    library gets an alias symbol at the same address -- see
    tools/add_alias_symbols.py, which consumes this list."""
    return "".join(f"{alias}\t{primary}\n" for alias, primary in aliases)


def render_stub_assembly(module: str, symbols: list[str]) -> str:
    lines = [f"/* Auto-generated NID import provider for {module}. */", ".text"]
    for symbol in symbols:
        lines += [
            f'.globl "{symbol}"',
            f'.type "{symbol}", @function',
            f'"{symbol}":',
            "    ret",
            f'.size "{symbol}", .-"{symbol}"',
        ]
    lines.append('.section .note.GNU-stack,"",@progbits')
    return "\n".join(lines) + "\n"


def render_metadata_assembly(names: list[str]) -> str:
    """The SCE dynamic entries name modules and libraries by .dynstr offset,
    and lld only puts a string in .dynstr if some dynamic symbol has that
    name. These zero-byte objects exist to carry those names and nothing
    else; tools/stamp_payload_prx.py patches the offsets afterwards."""
    lines = ["/* Auto-generated link-only SCE dynamic string markers. */", ".data"]
    for name in names:
        lines += [
            f'.globl "{name}"',
            f'.protected "{name}"',
            f'.type "{name}", @object',
            f'"{name}":',
            "    .byte 0",
            f'.size "{name}", 1',
        ]
    lines.append('.section .note.GNU-stack,"",@progbits')
    return "\n".join(lines) + "\n"


def write_if_changed(path: Path, data: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists() and path.read_text(encoding="utf-8") == data:
        return
    path.write_text(data, encoding="utf-8")


def build(meta: ModuleMeta, undefined: list[str]) -> dict:
    renames: list[tuple[str, str]] = []
    aliases: list[tuple[str, str]] = []
    export_symbols: list[str] = []
    primary: dict[str, str] = {}

    for name, symbol, _library in meta.exports():
        export_symbols.append(symbol)
        if name in primary:
            aliases.append((symbol, primary[name]))
        else:
            primary[name] = symbol
            renames.append((name, symbol))

    imports: dict[str, list[str]] = {module: [] for module in meta.import_modules}
    for name in undefined:
        module = classify(name)
        if module not in imports:
            raise ValueError(
                f"{name!r} imports from {module}, which is not in the declared "
                f"import list {list(meta.import_modules)}. Add it to "
                f"PRX_IMPORT_MODULES in the Makefile -- appending is safe, "
                f"inserting renumbers every library after it."
            )
        imports[module].append(name)
        renames.append((name, f"{name_to_nid(name)}{meta.import_suffix(module)}"))

    metadata = meta.dynstr_names()
    return {
        "renames": renames,
        "aliases": aliases,
        "export_symbols": export_symbols,
        "imports": imports,
        "metadata": metadata,
        "linked_symbols": export_symbols + metadata,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--pemd", type=Path, required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument(
        "--import-modules",
        required=True,
        help="the imported modules, in ABI order; their order sets every "
        "module and library id, so it is declared once by the Makefile",
    )
    parser.add_argument("--undefined", type=Path, required=True)
    parser.add_argument("--response", type=Path, required=True)
    parser.add_argument("--version-script", type=Path, required=True)
    parser.add_argument("--rename-map", type=Path, required=True)
    parser.add_argument("--alias-list", type=Path, required=True)
    parser.add_argument("--metadata-asm", type=Path, required=True)
    parser.add_argument("--stub-dir", type=Path, required=True)
    parser.add_argument("--meta-json", type=Path, required=True)
    args = parser.parse_args()

    import_modules = tuple(args.import_modules.replace(",", " ").split())
    if not import_modules:
        raise SystemExit("--import-modules is empty")

    meta = parse_pemd(args.pemd, args.target, import_modules)
    plan = build(meta, read_undefined(args.undefined))

    write_if_changed(args.response, render_response(plan["linked_symbols"]))
    write_if_changed(args.version_script, render_version_script(plan["linked_symbols"]))
    write_if_changed(args.rename_map, render_rename_map(plan["renames"]))
    write_if_changed(args.alias_list, render_alias_list(plan["aliases"]))
    write_if_changed(args.metadata_asm, render_metadata_assembly(plan["metadata"]))

    counts = []
    for module, names in plan["imports"].items():
        suffix = meta.import_suffix(module)
        symbols = [f"{name_to_nid(name)}{suffix}" for name in names]
        write_if_changed(
            args.stub_dir / f"{module}.imports.S", render_stub_assembly(module, symbols)
        )
        write_if_changed(
            args.stub_dir / f"{module}.imports.txt", "\n".join(names) + "\n"
        )
        counts.append(f"{module}={len(names)}")

    write_if_changed(
        args.meta_json,
        json.dumps(
            {
                "module": meta.module,
                "target": meta.target,
                "soname": meta.soname,
                "import_modules": list(meta.import_modules),
                "export_libraries": [
                    {"name": lib.name, "id": lib.library_id, "version": lib.version}
                    for lib in meta.libraries
                ],
                "dynamic": [
                    {"tag": tag, "value": value, "name": name}
                    for tag, value, name in meta.dynamic_entries()
                ],
                "dynstr_names": plan["metadata"],
            },
            indent=2,
        )
        + "\n",
    )

    print(
        f"{meta.target}: module={meta.module} "
        f"exports={len(plan['export_symbols'])} "
        f"(aliases={len(plan['aliases'])}) "
        f"libs={len(meta.libraries)}@{meta.libraries[0].library_id}.. "
        f"imports {' '.join(counts)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
