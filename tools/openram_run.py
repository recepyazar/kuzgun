#!/usr/bin/env python3
"""Run the OpenRAM git checkout (tools/src/OpenRAM, $OPENRAM_HOME/..) as the `openram`
package, even though an older pip `openram` (1.2.48) is installed in the same venv.
Usage: openram_run.py <script: sram_compiler.py|sram_char.py|...> [args...]"""
import os, sys, importlib.util, runpy
root = os.path.abspath(os.path.join(os.environ["OPENRAM_HOME"], ".."))
spec = importlib.util.spec_from_file_location("openram", os.path.join(root, "__init__.py"),
                                              submodule_search_locations=[root])
mod = importlib.util.module_from_spec(spec)
sys.modules["openram"] = mod
spec.loader.exec_module(mod)
script = os.path.join(root, sys.argv[1])
sys.path.insert(0, root)
sys.argv = [script] + sys.argv[2:]
runpy.run_path(script, run_name="__main__")
