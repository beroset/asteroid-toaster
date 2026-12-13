import os
from django.core.management import call_command
from orm.models import (Project, ProjectLayer, ProjectTarget, ToasterSetting,
                        Release, BitbakeVersion, signal_runbuilds)
from bldcontrol.models import BuildRequest

mode = os.environ["AT_MODE"]
machines = os.environ["AT_MACHINES"].split()
workdir = os.environ["AT_WORKDIR"]
prefix = os.environ["AT_PREFIX"]
image = os.environ["AT_IMAGE"]
layers = os.environ.get("AT_LAYERS", "").split()


def pname(machine):
    return prefix + machine


def say(msg):
    print("[asteroid-toaster] " + msg, flush=True)


def set_setting(name, value):
    s, _ = ToasterSetting.objects.get_or_create(name=name)
    s.value = value
    s.save()


def local_release():
    # A bitbake "version" with no git URL makes Toaster use the bitbake that
    # sits in src/oe-core/bitbake instead of cloning one; the release is just
    # a label shown in the UI.
    bbv, _ = BitbakeVersion.objects.get_or_create(
        name="asteroid-local", defaults=dict(giturl="", branch="", dirpath=""))
    rel, _ = Release.objects.get_or_create(
        name="asteroid",
        defaults=dict(
            description="AsteroidOS (layers from prepare-build.sh)",
            bitbake_version=bbv,
            branch_name=os.environ.get("AT_OE_BRANCH") or "HEAD",
            helptext="Builds use the layers checked out in src/ by asteroid-toaster."))
    return bbv, rel


def do_import():
    # Defaults Toaster copies into every new project.  IMAGE_FSTYPES is left
    # empty on purpose: Toaster writes it into local.conf, and an empty value
    # lets each watch's machine config supply its own types (ext4).
    set_setting("DEFCONF_DISTRO", "asteroid")
    set_setting("DEFCONF_PACKAGE_CLASSES", "package_ipk")
    set_setting("DEFCONF_IMAGE_FSTYPES", "")
    set_setting("DEFCONF_IMAGE_INSTALL:append", "")
    set_setting("DEFCONF_DL_DIR", os.path.join(workdir, "downloads"))
    set_setting("DEFCONF_SSTATE_DIR", os.path.join(workdir, "sstate-cache"))
    bbv, rel = local_release()

    for m in machines:
        bdir = os.path.join(workdir, "build-" + m)
        project = Project.objects.filter(name=pname(m)).first()
        if project is None:
            say("importing %s from %s" % (pname(m), bdir))
            call_command("buildimport", name=pname(m), path=bdir,
                         callback="", command="import")
        else:
            have = set(pl.layercommit.layer.local_source_dir
                       for pl in ProjectLayer.objects.filter(project=project))
            missing = [l for l in layers if l not in have]
            if missing:
                say("%s: adding layers %s" % (pname(m), " ".join(missing)))
                call_command("buildimport", name=pname(m), path=bdir,
                             callback="", command="reconfigure")

        project = Project.objects.get(name=pname(m))
        project.bitbake_version = bbv
        project.release = rel
        project.builddir = bdir
        project.merged_attr = True
        project.short_description = ("AsteroidOS " + m)[:50]
        project.save()
        # Finish the "project specific" import the way Toaster's own
        # "Update project" button does, so it behaves as a normal project.
        project.set_variable(Project.PROJECT_SPECIFIC_CALLBACK, "")
        project.set_variable(Project.PROJECT_SPECIFIC_ISNEW, "")
        project.set_variable(Project.PROJECT_SPECIFIC_STATUS, Project.PROJECT_SPECIFIC_NONE)
        project.set_variable("INTERNAL_PROJECT_SPECIFIC_SKIPRELEASE", "")
        project.set_variable(Project.PROJECT_SPECIFIC_DEFAULTIMAGE, image)
        project.set_variable("MACHINE", m)
    say("%d project(s) ready" % len(machines))


def do_queue():
    busy = (BuildRequest.REQ_CREATED, BuildRequest.REQ_QUEUED, BuildRequest.REQ_INPROGRESS)
    for m in machines:
        project = Project.objects.filter(name=pname(m)).first()
        if project is None:
            say("no project %s; is %s in DEVICES?" % (pname(m), m))
            continue
        if BuildRequest.objects.filter(project=project, state__in=busy).exists():
            say("%s already has a build queued or running" % pname(m))
            continue
        # Same steps as the Build button (toastergui XhrBuildRequest).
        ProjectTarget.objects.filter(project=project).delete()
        ProjectTarget.objects.create(project=project, target=image, task="")
        project.schedule_build()
        say("queued %s for %s" % (image, m))
    if os.environ.get("AT_SIGNAL", "1") == "1":
        signal_runbuilds()


def finish_requests(states, reason):
    """Close every BuildRequest in `states` and free the build environment.

    BuildRequest.save() silently ignores a state change to a lower number
    (cancelling=5 -> failed=3 is refused), so requests end as Toaster ends a
    cancelled build: state "completed" with the build's outcome "cancelled".
    """
    from django.utils import timezone
    from orm.models import Build
    from bldcontrol.models import BuildEnvironment, BRError
    for br in BuildRequest.objects.filter(state__in=states):
        BRError.objects.create(req=br, errtype="asteroid-toaster",
                               errmsg=reason, traceback="")
        if br.build is not None:
            if br.build.outcome == Build.IN_PROGRESS:
                br.build.outcome = Build.CANCELLED
                br.build.completed_on = timezone.now()
                br.build.save()
            br.state = BuildRequest.REQ_COMPLETED
        else:
            br.state = BuildRequest.REQ_COMPLETED if br.state > BuildRequest.REQ_FAILED \
                       else BuildRequest.REQ_FAILED
        br.save()
        say("%s: %s" % (br.project.name, reason))
    freed = BuildEnvironment.objects.exclude(
        lock=BuildEnvironment.LOCK_FREE).update(lock=BuildEnvironment.LOCK_FREE)
    if freed:
        say("released the build environment lock")


def do_recover():
    # Run before Toaster starts, when nothing can be building.  A build that was
    # running when the container stopped stays "in progress" (or "cancelling")
    # with the build environment locked, and runbuilds' own cleanup never frees
    # that, so every later request would wait for the build directory forever.
    # No signal afterwards: runbuilds' start-up pass schedules what's queued.
    finish_requests((BuildRequest.REQ_INPROGRESS, BuildRequest.REQ_CANCELLING),
                    "interrupted: Toaster stopped while this build was running")


def do_clear():
    # Cancel everything not finished, queued requests included.
    finish_requests((BuildRequest.REQ_CREATED, BuildRequest.REQ_QUEUED,
                     BuildRequest.REQ_INPROGRESS, BuildRequest.REQ_CANCELLING),
                    "cancelled by 'asteroid-toaster clear'")


def do_hold():
    # Take Toaster's build environment for a bitbake run by hand, so runbuilds
    # can't start a queued build in the same (shared) TMPDIR meanwhile.  One
    # atomic free -> running update; fails if Toaster is using it.  LOCK_RUNNING
    # because runbuilds' cleanup frees a LOCK_LOCK after 30 seconds.
    from bldcontrol.models import BuildEnvironment
    taken = BuildEnvironment.objects.filter(
        lock=BuildEnvironment.LOCK_FREE).update(lock=BuildEnvironment.LOCK_RUNNING)
    if not taken:
        say("Toaster's build environment is in use; try again when it is idle")
        raise SystemExit(1)


def do_release():
    # Undo do_hold.  While held, runbuilds could not start a build, so the
    # running lock is ours.  Then start anything queued meanwhile.
    from bldcontrol.models import BuildEnvironment
    BuildEnvironment.objects.filter(
        lock=BuildEnvironment.LOCK_RUNNING).update(lock=BuildEnvironment.LOCK_FREE)
    if os.environ.get("AT_SIGNAL", "1") == "1":
        signal_runbuilds()


def do_list():
    for m in machines:
        project = Project.objects.filter(name=pname(m)).first()
        if project is None:
            print("%-18s (no project)" % m)
            continue
        br = BuildRequest.objects.filter(project=project).order_by("-pk").first()
        state = br.get_state_display() if br else "never built"
        print("%-18s project id %-4d last build: %s" % (m, project.pk, state))


{"import": do_import, "queue": do_queue, "list": do_list,
 "recover": do_recover, "clear": do_clear,
 "hold": do_hold, "release": do_release}[mode]()
