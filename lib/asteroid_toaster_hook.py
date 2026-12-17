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

And it fixes how Toaster's UI process (bb.ui.buildinfohelper) stores an
image's file list after a build:
  * for a regular file directly in the image root (/init, /default.prop on
    Android-based watches) the file loop computes the parent path as ""
    (the directory loop turns that into "/", the file loop doesn't), the
    lookup raises "Target_File matching query does not exist", and the rest
    of that image's file list is never stored.  Present in every bitbake up
    to at least master of 2026-12-10.
  * a build started from Toaster reuses the Build record created when it
    was queued, and its start time is never updated, so its duration
    includes all the time it waited in the queue (hours, when every watch
    is queued at once).  Also still in master of 2026-12-10.

And it shows, on the build dashboard, how long a build waited in Toaster's
queue before it started, next to the build time:
  * registers a secondsbetween template filter, and adds the line to
    builddashboard.html as Django reads it, the same way as the upstream
    "toaster: show how long a build waited in the queue" patch.  Both step
    aside once Toaster has that patch, and the template is left alone if
    its build time markup isn't recognised.

This patches each module when Toaster imports it.  The two oe-core fixes only
apply to bitbake >= 2.16; the spacing and root-file fixes apply to every
version.
"""
import builtins
import importlib.abc
import importlib.util
import os
import re
import sys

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


def _patch_buildinfohelper(module):
    cls = getattr(module, "ORMWrapper", None)
    if cls is None or getattr(cls, "_asteroid_patched", False):
        return
    orig_cached_get = cls._cached_get

    def _cached_get(self, clazz, **kwargs):
        # A root-level file's parent comes out as "": the image root is "/".
        if getattr(clazz, "__name__", "") == "Target_File" and kwargs.get("path") == "":
            kwargs["path"] = "/"
        return orig_cached_get(self, clazz, **kwargs)

    orig_get_build = cls.get_or_create_build_object

    def get_or_create_build_object(self, brbe, *args, **kwargs):
        build = orig_get_build(self, brbe, *args, **kwargs)
        if brbe is not None:
            # Toaster-triggered: the record dates from when it was queued.
            # Start the clock now, when the build really starts (or at the
            # event time, where bitbake passes one).
            from django.utils import timezone
            started_on = kwargs.get("started_on") or (args[1] if len(args) > 1 else None)
            build.started_on = started_on or timezone.now()
            build.save()
        return build

    cls._cached_get = _cached_get
    cls.get_or_create_build_object = get_or_create_build_object
    cls._asteroid_patched = True


def _patch_projecttags(module):
    register = getattr(module, "register", None)
    if register is None or "secondsbetween" in register.filters:
        return

    def secondsbetween(start, end):
        """Seconds from datetime start to datetime end; 0 if either is missing"""
        try:
            return max((end - start).total_seconds(), 0)
        except TypeError:
            return 0

    register.filter(name="secondsbetween")(secondsbetween)


# The build time on the build dashboard, as in bitbake 2.12 to master:
_BUILD_TIME_END = re.compile(
    r"\{\{ build\.timespent_seconds\|sectohms \}\}\s*\{% endif %\}\s*</span>\n")
_QUEUE_WAIT = """\
        {% with request=build.get_buildrequest %}{% if request %}
          {% with wait=request.created|secondsbetween:build.started_on %}{% if wait %}
            <span class="text-muted">(after {{ wait|sectohms }} in the queue)</span>
          {% endif %}{% endwith %}
        {% endif %}{% endwith %}
"""


def _add_queue_wait(source):
    if "in the queue" in source:            # Toaster already shows it
        return source
    m = _BUILD_TIME_END.search(source)
    if m is None:                           # markup changed: leave it alone
        return source
    return source[:m.end()] + _QUEUE_WAIT + source[m.end():]


def _patch_template_loader(module):
    cls = getattr(module, "Loader", None)
    if cls is None or getattr(cls, "_asteroid_patched", False):
        return
    orig_get_contents = cls.get_contents

    def get_contents(self, origin):
        source = orig_get_contents(self, origin)
        if origin.template_name == "builddashboard.html":
            source = _add_queue_wait(source)
        return source

    cls.get_contents = get_contents
    cls._asteroid_patched = True


_PATCHERS = {
    "bldcontrol.localhostbecontroller": _patch,
    "bb.ui.buildinfohelper": _patch_buildinfohelper,
    "toastergui.templatetags.projecttags": _patch_projecttags,
    # app_directories.Loader, which finds Toaster's templates, inherits
    # get_contents from this one.
    "django.template.loaders.filesystem": _patch_template_loader,
}


class _Finder(importlib.abc.MetaPathFinder):
    def find_spec(self, name, path, target=None):
        patcher = _PATCHERS.get(name)
        if patcher is None:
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
            patcher(module)

        spec.loader.exec_module = exec_and_patch
        return spec


# Only Toaster's processes have TOASTER_DIR set; leave everything else alone.
if os.environ.get("TOASTER_DIR") and not any(isinstance(f, _Finder) for f in sys.meta_path):
    sys.meta_path.insert(0, _Finder())
