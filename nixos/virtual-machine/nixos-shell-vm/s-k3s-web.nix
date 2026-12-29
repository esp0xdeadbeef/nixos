# Production website workload for the prod k3s cluster.
#
# The VM syncs the www repository checkout; the physical host builds the
# immutable image from that checkout and publishes it on the shared persist
# path; this service imports the image and renders the Deployment/Service (and,
# only after the explicit ingress-enabled marker is present, the Ingress).
# Runtime config stays in SOPS and is applied as a Kubernetes Secret via
# kubectl from a tmpfs path, never written to the persisted manifests tree.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  webSopsFile = relativeRepo.sourcePath "secrets/k3s-web-prod.yaml";
  sourceDir = "/persist/srv/www/source";
  stateDir = "/persist/srv/www/state";
  imageLink = "${stateDir}/web-image.tar";
  imageTagFile = "${stateDir}/web-image.tag";
  imageRevFile = "${stateDir}/web-image.revision";
  ingressMarker = "${stateDir}/ingress-enabled";
  manifestDir = "/var/lib/rancher/k3s/server/manifests";
  envSecret = config.sops.secrets.web_env.path;
  tokenSecret = config.sops.secrets.web_github_token.path;
  domainsSecret = config.sops.secrets.web_domains.path;

  syncScript = pkgs.writeShellApplication {
    name = "k3s-web-sync";
    runtimeInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gitMinimal
      pkgs.gnugrep
      pkgs.gnused
      config.services.k3s.package
    ];
    text = ''
      set -euo pipefail
      src=${lib.escapeShellArg sourceDir}
      state=${lib.escapeShellArg stateDir}
      image_link=${lib.escapeShellArg imageLink}
      tag_file=${lib.escapeShellArg imageTagFile}
      rev_file=${lib.escapeShellArg imageRevFile}
      marker=${lib.escapeShellArg ingressMarker}
      manifest_dir=${lib.escapeShellArg manifestDir}
      env_file=${lib.escapeShellArg envSecret}
      token_file=${lib.escapeShellArg tokenSecret}
      domains_file=${lib.escapeShellArg domainsSecret}

      install -d -m 0755 "$src" "$state" "$manifest_dir"
      if [ ! -s "$token_file" ]; then
        echo "web sync: missing GitHub token secret" >&2
        exit 1
      fi

      askpass=$(mktemp /run/k3s-web-askpass.XXXXXX)
      trap 'rm -f "$askpass"' EXIT
      cat > "$askpass" <<'EOF'
      #!/bin/sh
      case "$1" in
        *Username*) printf 'x-access-token\n' ;;
        *Password*) tr -d '\r\n' < "$TOKEN_FILE" ;;
        *) printf '\n' ;;
      esac
      EOF
      chmod 0700 "$askpass"
      export GIT_ASKPASS="$askpass" GIT_TERMINAL_PROMPT=0 TOKEN_FILE="$token_file"

      if [ -d "$src/.git" ]; then
        git -C "$src" remote set-url origin https://github.com/esp0xdeadbeef/www.git
        if ! git -C "$src" fetch --depth=1 origin main \
          || ! git -C "$src" checkout -B main FETCH_HEAD \
          || ! git -C "$src" reset --hard FETCH_HEAD; then
          echo "web sync: remote update failed; keeping existing checkout" >&2
        fi
      else
        tmp=$(mktemp -d "$(dirname "$src")/source.tmp.XXXXXX")
        if git clone --depth=1 --branch main https://github.com/esp0xdeadbeef/www.git "$tmp/repo"; then
          rm -rf "$src"
          mv "$tmp/repo" "$src"
        fi
        rm -rf "$tmp"
      fi
      if [ ! -d "$src/.git" ]; then
        echo "web sync: no source checkout available" >&2
        exit 1
      fi
      rev=$(git -C "$src" rev-parse HEAD)
      env_hash=$(sha256sum "$env_file" | cut -d' ' -f1)

      k3s kubectl create namespace web --dry-run=client -o yaml | k3s kubectl apply -f - >/dev/null
      if [ -r "$env_file" ]; then
        k3s kubectl -n web create secret generic web-env \
          --from-env-file="$env_file" --dry-run=client -o yaml \
          | k3s kubectl apply -f - >/dev/null
      fi

      if [ ! -r "$tag_file" ] || [ ! -r "$rev_file" ] \
        || [ "$(tr -d '\r\n' < "$rev_file")" != "$rev" ]; then
        echo "web sync: waiting for host-built image for $rev" >&2
        exit 0
      fi
      tag=$(tr -d '\r\n' < "$tag_file")
      if ! k3s ctr images ls -q 2>/dev/null | grep -Fxq "$tag"; then
        k3s ctr images import "$(readlink -f "$image_link")" >/dev/null
      fi

      tmp=$(mktemp "$manifest_dir/.web-workload.XXXXXX")
      cat > "$tmp" <<YAML
      apiVersion: v1
      kind: Namespace
      metadata:
        name: web
      ---
      apiVersion: v1
      kind: PersistentVolumeClaim
      metadata:
        name: web-branding
        namespace: web
      spec:
        accessModes: [ ReadWriteOnce ]
        storageClassName: longhorn
        resources:
          requests:
            storage: 128Mi
      ---
      apiVersion: v1
      kind: Service
      metadata:
        name: web
        namespace: web
      spec:
        selector:
          app: web
        ports:
          - name: http
            port: 80
            targetPort: 8080
      ---
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: web
        namespace: web
      spec:
        replicas: 1
        strategy:
          type: Recreate
        selector:
          matchLabels:
            app: web
        template:
          metadata:
            labels:
              app: web
            annotations:
              web-env-hash: "$env_hash"
          spec:
            securityContext:
              fsGroup: 1000
            initContainers:
              - name: init-branding
                image: $tag
                imagePullPolicy: IfNotPresent
                command: ["/bin/sh", "-c", "mkdir -p /var/lib/web/branding && chown -R 1000:1000 /var/lib/web"]
                securityContext:
                  runAsUser: 0
                  allowPrivilegeEscalation: true
                volumeMounts:
                  - name: branding
                    mountPath: /var/lib/web
            containers:
              - name: web
                image: $tag
                imagePullPolicy: IfNotPresent
                ports:
                  - name: http
                    containerPort: 8080
                envFrom:
                  - secretRef:
                      name: web-env
                env:
                  - { name: HOST, value: "0.0.0.0" }
                  - { name: PORT, value: "8080" }
                  - { name: WEB_ROOT, value: "webpagina" }
                  - { name: WEB_SITE_BRANDING_DIR, value: "/var/lib/web/branding" }
                  - { name: HOME, value: "/tmp" }
                securityContext:
                  runAsUser: 1000
                  runAsGroup: 1000
                  allowPrivilegeEscalation: false
                readinessProbe:
                  httpGet:
                    path: /.well-known/security.txt
                    port: 8080
                  initialDelaySeconds: 3
                  periodSeconds: 5
                  failureThreshold: 12
                livenessProbe:
                  tcpSocket:
                    port: 8080
                  initialDelaySeconds: 10
                  periodSeconds: 10
                volumeMounts:
                  - name: branding
                    mountPath: /var/lib/web
                  - name: tmp
                    mountPath: /tmp
            volumes:
              - name: branding
                persistentVolumeClaim:
                  claimName: web-branding
              - name: tmp
                emptyDir: {}
      YAML
      chmod 0644 "$tmp"
      mv -f "$tmp" "$manifest_dir/web-workload.yaml"
      k3s kubectl apply -f "$manifest_dir/web-workload.yaml" >/dev/null

      if [ -e "$marker" ] && [ -r "$domains_file" ]; then
        tmp=$(mktemp "$manifest_dir/.web-ingress.XXXXXX")
        {
          echo "apiVersion: networking.k8s.io/v1"
          echo "kind: Ingress"
          echo "metadata:"
          echo "  name: web"
          echo "  namespace: web"
          echo "  annotations:"
          echo "    traefik.ingress.kubernetes.io/router.priority: \"30\""
          echo "spec:"
          echo "  ingressClassName: traefik"
          echo "  rules:"
          while IFS= read -r d; do
            [ -n "$d" ] || continue
            printf '    - host: %s\n' "$d"
            printf '      http:\n        paths:\n          - path: /\n            pathType: Prefix\n'
            printf '            backend:\n              service:\n                name: web\n                port:\n                  number: 80\n'
          done < "$domains_file"
        } > "$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" "$manifest_dir/web-ingress.yaml"
        k3s kubectl apply -f "$manifest_dir/web-ingress.yaml" >/dev/null
      else
        rm -f "$manifest_dir/web-ingress.yaml"
        if k3s kubectl -n web get ingress web >/dev/null 2>&1; then
          k3s kubectl -n web delete ingress web >/dev/null
        fi
      fi
    '';
  };
in
{
  sops.secrets.web_env = {
    sopsFile = webSopsFile;
    key = "web/env";
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "k3s-web-sync.service" ];
  };
  sops.secrets.web_github_token = {
    sopsFile = webSopsFile;
    key = "web/github_token";
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "k3s-web-sync.service" ];
  };
  sops.secrets.web_domains = {
    sopsFile = webSopsFile;
    key = "web/domains";
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "k3s-web-sync.service" ];
  };

  systemd.tmpfiles.rules = [
    "d /persist/srv/www 0755 root root -"
    "d ${sourceDir} 0755 root root -"
    "d ${stateDir} 0755 root root -"
  ];

  systemd.services.k3s-web-sync = {
    description = "Sync www source, import the host-built image and apply the prod web workload";
    after = [
      "network-online.target"
      "sops-install-secrets.service"
      "k3s.service"
    ];
    wants = [
      "network-online.target"
      "sops-install-secrets.service"
    ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "10min";
    };
    script = lib.getExe syncScript;
  };

  systemd.timers.k3s-web-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "2min";
      AccuracySec = "30s";
      Persistent = true;
    };
  };
}
