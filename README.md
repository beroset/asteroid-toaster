# asteroid-toaster
A containerized web-ui builder for AsteroidOS

## About asteroid-toaster
This project defines a software container using [`podman`](https://podman.io/) that can then be used to build AsteroidOS for any supported device or all of them, using the [`toaster`](https://docs.yoctoproject.org/toaster-manual/index.html) browser-based interface.  

You can then use any browser to remotely monitor and control builds.  A example screen from an iPhone 14 browser is shown below:
<p align="center">
<img src="images/screenshot.png" alt="iPhone screen shot" width="393"></br>
<i>Figure 1: Example iPhone browser screen shot</i>
</p>

You can also view the status of any particular project as shown in the screen shot below.
<p align="center">
<img src="images/anthias.png" alt="single project screen shot" width="712"></br>
<i>Figure 2: single project screen shot</i>
</p>

## Building the container
The software container needs to be built first.  To build directly from the git repository and set it up to build the lastest version (`master` branch):

```
podman build -t asteroid-toaster:latest --build-arg ASTEROID_BRANCH=master --build-arg TAR_VERSION= https://github.com/beroset/asteroid-toaster.git
```
**IMPORTANT**:  omitting these `--build-arg` options will result in the container defaulting to the older 2.0 release which is not compatible with the `master` branch.

## Starting the container
Create a directory `asteroid-toaster` and then run the container:

```
podman run -d --name asteroid-toaster --replace --userns keep-id -p 0.0.0.0:8000:8000 -e RM_WORK=1 -v ~/asteroid-toaster:/asteroid:z asteroid-toaster
```

This runs the container in detached mode (`-d`), creating a running instance named "asteroid-toaster" (`--name asteroid-toaster`), replacing an existing container named "asteroid-toaster" if it exists (`--replace`).
It keeps the existing user id (`--userns keep-id`) and exposes the IPv4 port 8000 in the container as port 8000 on the host.  
It further specifies that [`RM_WORK`](https://docs.yoctoproject.org/dev/ref-manual/classes.html#ref-classes-rm-work) should be used, which saves a lot of disk space by deleting the work directory after each successful recipe build.

All watches build in one shared `tmp` directory (`~/asteroid-toaster/tmp`), just as `prepare-build.sh` builds every machine in a single `build/tmp`.
Work that one watch has already done (native tools, the cross toolchain, packages shared by watches with the same CPU architecture) is reused by the others directly, instead of being restored from the sstate cache into a separate `tmp` for each watch.
Each watch still has its own build directory (`build-<machine>`) with its own `conf/local.conf`.
Because the `tmp` directory is shared, only one `bitbake` may run at a time: Toaster builds one watch at a time, so only run `bitbake` by hand while no Toaster build is running.
To give each watch its own `tmp` directory instead, add `-e SHARE_TMPDIR=0`.
Bitbake's persistent caches and the build history are shared the same way, in `~/asteroid-toaster/persistent` and `~/asteroid-toaster/buildhistory`; add `-e SHARE_CACHE=0` or `-e SHARE_BUILDHISTORY=0` to keep them per watch.

Settings that should apply to every watch go in `~/asteroid-toaster/common.conf`, which every watch's `local.conf` includes.
The container creates it on first start and never changes it afterwards.
Put anything that changes how packages are built there (for example `INHIBIT_PACKAGE_DEBUG_SPLIT = "1"`) rather than in a single watch's `local.conf`: watches with different settings would keep re-running each other's tasks in the shared `tmp` directory.

## Using the container
You can check to see if the container is fully initialized by either launching a browser and and opening the toaster UI running in the container:

```
xdg-open http://localhost:8000
```

Or from the command line you can wait for a "Toaster is ready" message by monitoring the container's log.

```
podman logs -f asteroid-toaster
```

To queue a single build (`dory` in this example) from the command line, use this:
```
podman exec asteroid-toaster asteroid-toaster queue dory
```

You can also specify multiple watch code names on that same command line, or you can build all of them by not specifying any names:

```
podman exec asteroid-toaster asteroid-toaster queue
```


# Other commands
You can get a list of the status of all projects:
```
podman exec asteroid-toaster asteroid-toaster list
```

To run `bitbake` by hand in one watch's build directory (here, cleaning `dory`'s kernel), use the `bitbake` command rather than calling `bitbake` directly:
```
podman exec -it asteroid-toaster asteroid-toaster bitbake dory -c clean linux-dory
```
Because all watches share one `tmp` directory, it refuses to start while Toaster is building, and it keeps Toaster from starting a queued build until it has finished.
