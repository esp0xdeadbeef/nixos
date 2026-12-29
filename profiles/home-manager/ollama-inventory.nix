{
  # Ollama hosts reachable over the Nebula mesh. `identity` names the entry in
  # ssh-keys/manifest.json whose sshTarget is used for firewall-safe probing
  # over SSH; `port` is the services.ollama port on that host. No addresses,
  # model names or secrets live here.
  l-esp = {
    identity = "l-esp";
    port = 11434;
  };
  l-envil = {
    identity = "l-envil";
    port = 11434;
  };
}
