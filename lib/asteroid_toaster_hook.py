"""Make Toaster >= bitbake 2.16 build projects whose layers are all local.

Since "toaster: support bitbake-setup" (bitbake 2.16), LocalhostBEController:
  * learns oe-core's location (oecore_dirname) only while git-cloning a layer
    named 'openembedded-core'.  With local layers it stays None and every
    build dies in os.path.join(None, 'oe-init-build-env') with "expected str,
    bytes or os.PathLike object, not NoneType".
  * decides whether a project is a bitbake-setup install from the third word
    of its release description, and counts anything unparseable as one.  That
    route needs an init-build-env file asteroid-toaster's builds don't have.

It also fixes the format of the variables Toaster writes into local.conf:
  * the merged-config writer uses '%s="%s"', and bitbake 2.18 warns about each
    line ("has a lack of whitespace around the assignment").

This patches the module when Toaster imports it.  The two oe-core fixes only
apply to bitbake >= 2.16; the spacing fix applies to every version.
"""
import builtins
import importlib.abc
import importlib.util
import os
import re
import sys

_TARGET = "bldcontrol.localhostbecontroller"
_RELEASE = "asteroid"          # the Release asteroid-toaster creates


def _find_oecore(layers):
    for brlayer in layers:
        paths = [getattr(brlayer, "local_source_dir", None)]
        try:
            paths.append(brlayer.layer_version.layer.local_source_dir)
        except Exception:
            pass
        for path in paths:
            if path:
                top = os.path.normpath(os.path.join(path, ".."))
                if os.path.exists(os.path.join(top, "oe-init-build-env")):
                    return top
    base = os.environ.get("BBBASEDIR")
    if base:
        top = os.path.normpath(os.path.join(base, ".."))
        if os.path.exists(os.path.join(top, "oe-init-build-env")):
            return top
    return None


_ASSIGNMENT = re.compile(r'^([^\s="]+)="(.*)"\n?$', re.S)


class _SpacedToasterSection:
    """File wrapper: inside the TOASTER_CONFIG section, write NAME="v" as
    NAME = "v".  Everything else (the user's own lines) passes through as is."""

    def __init__(self, f):
        self._f = f
        self._in_section = False

    def write(self, s):
        if "TOASTER_CONFIG_PROLOG" in s:
            self._in_section = True
        elif "TOASTER_CONFIG_EPILOG" in s:
            self._in_section = False
        elif self._in_section:
            m = _ASSIGNMENT.match(s)
            if m:
                s = '%s = "%s"\n' % (m.group(1), m.group(2))
        return self._f.write(s)

    def __enter__(self):
        self._f.__enter__()
        return self

    def __exit__(self, *exc):
        return self._f.__exit__(*exc)

    def __getattr__(self, name):
        return getattr(self._f, name)


def _open(file, mode="r", *args, **kwargs):
    f = builtins.open(file, mode, *args, **kwargs)
    if "w" in mode and str(file).endswith(os.path.join("conf", "local.conf")):
        return _SpacedToasterSection(f)
    return f


def _patch(module):
    cls = getattr(module, "LocalhostBEController", None)
    if cls is None or getattr(cls, "_asteroid_patched", False):
        return
    # The module looks up open() in its own globals before builtins.
    module.open = _open
    cls._asteroid_patched = True
    if "oecore_dirname" not in cls.__init__.__code__.co_names:
        return                  # pre-2.16 controller: no oe-core fixes needed
    orig_set_layers = cls.setLayers
    orig_trigger = cls.triggerBuild

    def setLayers(self, bitbake, layers, targets):
        result = orig_set_layers(self, bitbake, layers, targets)
        if not getattr(self, "oecore_dirname", None):
            self.oecore_dirname = _find_oecore(layers)
        if not getattr(self, "bitbake_dirname", None) and self.oecore_dirname:
            self.bitbake_dirname = os.path.join(self.oecore_dirname, "bitbake")
        return result

    def triggerBuild(self, bitbake, layers, variables, targets, brbe):
        # triggerBuild reads bitbake.req.project.release.description; Django
        # caches these related objects, so this in-memory change (never
        # saved) is what it sees.  "Yocto Project 5.0 ..." parses as a
        # pre-bitbake-setup release, i.e. the classic oe-init-build-env route.
        release = bitbake.req.project.release
        if release is not None and release.name == _RELEASE:
            release.description = "Yocto Project 5.0 (asteroid-toaster: oe-init-build-env layout)"
        return orig_trigger(self, bitbake, layers, variables, targets, brbe)

    cls.setLayers = setLayers
    cls.triggerBuild = triggerBuild


class _Finder(importlib.abc.MetaPathFinder):
    def find_spec(self, name, path, target=None):
        if name != _TARGET:
            return None
        sys.meta_path.remove(self)
        try:
            spec = importlib.util.find_spec(name)
        finally:
            sys.meta_path.insert(0, self)
        if spec is None or spec.loader is None:
            return spec
        exec_module = spec.loader.exec_module

        def exec_and_patch(module):
            exec_module(module)
            _patch(module)

        spec.loader.exec_module = exec_and_patch
        return spec


# Only Toaster's processes have TOASTER_DIR set; leave everything else alone.
if os.environ.get("TOASTER_DIR") and not any(isinstance(f, _Finder) for f in sys.meta_path):
    sys.meta_path.insert(0, _Finder())
