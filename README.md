# dms-docker

Docker for [DankMaterialShell](https://github.com/AvengeMedia/DankMaterialShell): containers and compose projects in the bar.

- **Live, not polled.** A 400 KB Rust helper talks to the engine socket and follows `/events`. The bar updates the moment a container starts, stops or turns unhealthy.
- **Per-container CPU and memory** (the same maths as `docker stats`), sampled only while the panel is open.
- **Compose projects** grouped and collapsible, with `up -d`, restart and stop for the whole project.
- **Actions:** start, stop, restart, pause/resume, logs (`docker logs -f`) and shell (`bash`, falling back to `sh`) in your terminal.
- Health shown by colour: green running, amber starting/paused, red unhealthy.
- Works with rootless Docker through `DOCKER_HOST=unix://…`.

## Install

```sh
git clone https://github.com/Matnazar-Matnazarov/dms-docker ~/projects/dms-docker
~/projects/dms-docker/install.sh
```

Needs Rust (cargo) to build, and your user in the `docker` group. Then add **Docker** to a bar in Settings → Widgets.

## Helper

```
dms-docker watch              JSON snapshot now and after every container event
dms-docker snapshot           one JSON snapshot
dms-docker stats              CPU % and memory for running containers
dms-docker <action> <id>...   start | stop | restart | pause | unpause | kill | rm
```

MIT © Matnazar Matnazarov
