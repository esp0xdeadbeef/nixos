# Keep Python bytecode out of the store and the repo tree.
#
# CPython writes `__pycache__` next to the sources by default, which in a Nix
# store path is impossible and in a checkout pollutes `git status` and makes
# builds non-reproducible. Pointing PYTHONPYCACHEPREFIX at /dev/shm keeps the
# bytecode in RAM, where it is worthless to persist anyway.
{
  environment.variables.PYTHONPYCACHEPREFIX = "/dev/shm";

  environment.shellInit = ''
    export PYTHONPYCACHEPREFIX="/dev/shm"
  '';

  # environment.variables/shellInit reach login shells, not systemd units.
  # Set the manager default too so service/subprocess Python (agent queue,
  # timers, scripts) also writes bytecode to non-persisted /dev/shm instead of
  # creating __pycache__ inside a persisted checkout.
  systemd.settings.Manager.DefaultEnvironment = "PYTHONPYCACHEPREFIX=/dev/shm";
}
