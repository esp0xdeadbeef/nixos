{ lib }:

# FS-991: render context-segmented k3s platform manifests from the normalized
# realization artifact only. Passing raw intent/inventory/CPM data fails closed.
let
  fail = msg: throw "k3s-context-renderer: ${msg}";
  toJson = v: builtins.toJSON v;

  sanitize = s: lib.replaceStrings [ "." "_" "/" ] [ "-" "-" "-" ] (lib.toLower s);

  requireRealization = realization:
    if !(builtins.isAttrs realization) then fail "realization must be an attrset"
    else if realization ? esp0xdeadbeef || realization ? pools || realization ? deployment || realization ? communicationContract
    then fail "raw intent/inventory input rejected; consume only normalized realization output"
    else if (realization.schemaRevision or "") != "gamp-workload-context-realization/v1"
    then fail "unsupported realization schema '${toString (realization.schemaRevision or "")}'"
    else if !(realization ? contexts) || !(builtins.isList realization.contexts)
    then fail "realization missing normalized contexts"
    else if !(realization ? policies) || (realization.policies.defaultDeny or false) != true
    then fail "realization missing default-deny policy contract"
    else if (realization.policies.rawIntentConsumed or false) != false
    then fail "realization must not report raw intent consumption"
    else realization;

  man = name: content: lib.nameValuePair name (toJson content);

  mkContextManifests = { realization, env, site, ctx }:
    let
      ns = ctx.ns;
      ctxName = ctx.name;
      ctxKey = ctx.contextKey or ctx.name;
      namespaceLabels = {
        "pod-security.kubernetes.io/enforce" = ctx.psa;
        "pod-security.kubernetes.io/audit" = ctx.psa;
        "pod-security.kubernetes.io/warn" = ctx.psa;
        "autopersist.io/context" = ctxKey;
        "autopersist.io/context-name" = ctxName;
        "autopersist.io/site" = site;
        "autopersist.io/environment" = env;
        "autopersist.io/tenant" = ctx.tenant;
        "autopersist.io/backup-encrypted" = "true";
      };
      roleName = "ctx-${sanitize ns}-runner";
      saName = "ctx-${sanitize ns}-runner";
      secretName = "ctx-${sanitize ns}-sops";
      nadName = "ctx-${sanitize ns}-net";
      ingressNs = realization.ingress.namespace or "ctx-ingress";
      ingressSa = realization.ingress.serviceAccount or "ctx-ingress-gateway";
      egressNs = realization.egress.namespace or "ctx-egress";
      egressPort = realization.egress.port or 3128;
      hostPlaceholder = "__SOPS_CONTEXT_DOMAIN_${lib.toUpper (sanitize ctxName)}__";

      ingressFrom = [
        {
          fromEndpoints = [
            {
              matchLabels = {
                "k8s:io.kubernetes.pod.namespace" = ingressNs;
                "app.kubernetes.io/name" = ingressSa;
              };
            }
          ];
        }
      ] ++ lib.optional (ctx.ingress == "operator") {
        fromEndpoints = [
          {
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = "ctx-operator";
            };
          }
        ];
      };
      egressRules = [
        {
          toEndpoints = [
            {
              matchLabels = {
                "k8s:io.kubernetes.pod.namespace" = "kube-system";
                "k8s-app" = "kube-dns";
              };
            }
          ];
          toPorts = [
            {
              ports = [
                { port = "53"; protocol = "UDP"; }
                { port = "53"; protocol = "TCP"; }
              ];
              rules.dns = [{ matchPattern = "*"; }];
            }
          ];
        }
        {
          toEndpoints = [
            {
              matchLabels = {
                "k8s:io.kubernetes.pod.namespace" = ns;
              };
            }
          ];
        }
      ] ++ lib.optional (ctx.egress == "proxy") {
        toEndpoints = [
          {
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = egressNs;
              "app.kubernetes.io/name" = "context-egress-proxy";
            };
          }
        ];
        toPorts = [
          {
            ports = [
              { port = toString egressPort; protocol = "TCP"; }
            ];
          }
        ];
      };

      manifests = [
        (man "contexts/${ns}/00-namespace.yaml" {
          apiVersion = "v1";
          kind = "Namespace";
          metadata = {
            name = ns;
            labels = namespaceLabels;
            annotations = {
              "autopersist.io/tenant" = ctx.tenant;
              "autopersist.io/prefix-ipv4" = if ctx.prefix4 == null then "" else ctx.prefix4;
              "autopersist.io/prefix-ipv6" = if ctx.prefix6 == null then "" else ctx.prefix6;
            };
          };
        })
        (man "contexts/${ns}/10-serviceaccount.yaml" {
          apiVersion = "v1";
          kind = "ServiceAccount";
          metadata = { name = saName; namespace = ns; labels."autopersist.io/context" = ctxName; };
          automountServiceAccountToken = true;
        })
        (man "contexts/${ns}/11-role.yaml" {
          apiVersion = "rbac.authorization.k8s.io/v1";
          kind = "Role";
          metadata = { name = roleName; namespace = ns; };
          rules = [
            {
              apiGroups = [ "" ];
              resources = [ "pods" "pods/log" "pods/exec" "configmaps" "services" "persistentvolumeclaims" ];
              verbs = [ "get" "list" "watch" "create" "update" "patch" "delete" ];
            }
            {
              apiGroups = [ "" ];
              resources = [ "secrets" ];
              resourceNames = [ secretName "ctx-${sanitize ns}-oidc" ];
              verbs = [ "get" ];
            }
          ];
        })
        (man "contexts/${ns}/12-rolebinding.yaml" {
          apiVersion = "rbac.authorization.k8s.io/v1";
          kind = "RoleBinding";
          metadata = { name = roleName; namespace = ns; };
          subjects = [{ kind = "ServiceAccount"; name = saName; namespace = ns; }];
          roleRef = { apiGroup = "rbac.authorization.k8s.io"; kind = "Role"; name = roleName; };
        })
        (man "contexts/${ns}/20-resourcequota.yaml" {
          apiVersion = "v1";
          kind = "ResourceQuota";
          metadata = { name = "ctx-${sanitize ns}-quota"; namespace = ns; };
          spec.hard = {
            "requests.cpu" = "4";
            "requests.memory" = "8Gi";
            "limits.cpu" = "8";
            "limits.memory" = "16Gi";
            "persistentvolumeclaims" = "4";
            "requests.storage" = "${toString ctx.storageGi}Gi";
            "pods" = "30";
          };
        })
        (man "contexts/${ns}/21-limitrange.yaml" {
          apiVersion = "v1";
          kind = "LimitRange";
          metadata = { name = "ctx-${sanitize ns}-limits"; namespace = ns; };
          spec.limits = [
            {
              type = "Container";
              defaultRequest = { cpu = "100m"; memory = "128Mi"; };
              default = { cpu = "1"; memory = "1Gi"; };
            }
          ];
        })
        (man "contexts/${ns}/30-pvc.yaml" {
          apiVersion = "v1";
          kind = "PersistentVolumeClaim";
          metadata = {
            name = "ctx-${sanitize ns}-data";
            namespace = ns;
            labels = {
              "autopersist.io/context" = ctxName;
              "autopersist.io/site" = site;
              "autopersist.io/backup" = "required";
            };
          };
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            storageClassName = "longhorn";
            resources.requests.storage = "${toString ctx.storageGi}Gi";
          };
        })
        (man "contexts/${ns}/31-backup-policy.yaml" {
          apiVersion = "v1";
          kind = "ConfigMap";
          metadata = { name = "ctx-${sanitize ns}-backup-policy"; namespace = ns; };
          data = {
            context = ctxName;
            namespace = ns;
            site = site;
            environment = env;
            target = ctx.backup.target or "nas";
            offsite = realization.backup.offsite or "offsite-encrypted";
            encrypted = "true";
            retentionDays = toString (ctx.backup.retentionDays or 14);
            noLiveCrossSiteCifs = "true";
            pvc = "ctx-${sanitize ns}-data";
          };
        })
        (man "contexts/${ns}/40-default-deny.yaml" {
          apiVersion = "networking.k8s.io/v1";
          kind = "NetworkPolicy";
          metadata = { name = "ctx-${sanitize ns}-default-deny"; namespace = ns; };
          spec = {
            podSelector = { matchLabels = { "autopersist.io/context" = ctxName; }; };
            policyTypes = [ "Ingress" "Egress" ];
          };
        })
        (man "contexts/${ns}/41-cilium-networkpolicy.yaml" {
          apiVersion = "cilium.io/v2";
          kind = "CiliumNetworkPolicy";
          metadata = { name = "ctx-${sanitize ns}-isolated"; namespace = ns; };
          spec = {
            endpointSelector = { matchLabels = { "autopersist.io/context" = ctxName; }; };
            ingress = ingressFrom;
            egress = egressRules;
          };
        })
        (man "contexts/${ns}/42-multus-nad.yaml" {
          apiVersion = "k8s.cni.cncf.io/v1";
          kind = "NetworkAttachmentDefinition";
          metadata = {
            name = nadName;
            namespace = ns;
            labels = {
              "autopersist.io/context" = ctxName;
              "autopersist.io/site" = site;
              "autopersist.io/overlay" = ctx.overlay;
            };
          };
          spec.config = toJson {
            cniVersion = "1.0.0";
            name = nadName;
            type = "bridge";
            bridge = "ctxbr-${sanitize ns}";
            vlan = ctx.vlan;
            ipam = {
              type = "host-local";
              ranges =
                lib.optional (ctx.prefix4 != null) {
                  subnet = ctx.prefix4;
                  rangeStart = ctx.prefix4;
                  rangeEnd = ctx.prefix4;
                };
              routes = lib.optional (ctx.prefix4 != null) { dst = "0.0.0.0/0"; gateway = ctx.prefix4; };
            };
          };
        })
        (man "contexts/${ns}/43-capsule-tenant.yaml" {
          apiVersion = "capsule.clastix.io/v1beta2";
          kind = "Tenant";
          metadata = {
            name = "ctx-${sanitize ns}";
            labels = namespaceLabels;
          };
          spec = {
            owners = {
              kind = "Group";
              name = "ctx-${sanitize ns}-owners";
            };
            resourceQuotas = [
              {
                hard = {
                  "requests.cpu" = "4";
                  "requests.memory" = "8Gi";
                  "requests.storage" = "${toString ctx.storageGi}Gi";
                };
              }
            ];
            storageClasses = [ "longhorn" ];
            networkPolicies = { enable = true; };
            nodeSelector = { "autopersist.io/site" = site; };
            ingressOptions = {
              allowAllHostnames = false;
              hostnameCollisionPolicy = "deny";
            };
          };
        })
        (man "contexts/${ns}/50-ingress.yaml" {
          apiVersion = "networking.k8s.io/v1";
          kind = "Ingress";
          metadata = {
            name = "ctx-${sanitize ns}-ingress";
            namespace = ns;
            labels = {
              "autopersist.io/context" = ctxName;
              "autopersist.io/site" = site;
            };
            annotations = {
              "autopersist.io/domain-secret-key" = ctx.domainKey;
              "autopersist.io/context" = ctxName;
              "autopersist.io/site" = site;
              "autopersist.io/environment" = env;
              "autopersist.io/ingress-placeholder" = hostPlaceholder;
              "nginx.ingress.kubernetes.io/ssl-redirect" = "true";
            };
          };
          spec = {
            rules = [
              {
                host = hostPlaceholder;
                http.paths = [
                  {
                    path = "/";
                    pathType = "Prefix";
                    backend.service = {
                      name = "ctx-${sanitize ns}-app";
                      port.number = 80;
                    };
                  }
                ];
              }
            ];
            tls = [{ hosts = [ hostPlaceholder ]; }];
          };
        })
      ];
    in
    manifests;

  clusterManifests = { realization, env, site }:
    [
      (man "cluster/cilium-default-deny.yaml" {
        apiVersion = "cilium.io/v2";
        kind = "CiliumClusterwideNetworkPolicy";
        metadata = { name = "autopersist-context-default-deny"; };
        spec = { endpointSelector = { }; ingress = [ ]; egress = [ ]; };
      })
      (man "cluster/kyverno-context-guardrails.yaml" {
        apiVersion = "kyverno.io/v1";
        kind = "ClusterPolicy";
        metadata = { name = "autopersist-context-guardrails"; };
        spec = {
          validationFailureAction = "Enforce";
          background = true;
          rules = [
            {
              name = "disallow-host-access";
              match.any = [
                {
                  resources = { kinds = [ "Pod" ]; };
                  namespaces = [ "ctx-*" ];
                }
              ];
              validate = {
                message = "Context workloads have no host/hypervisor access (URS-45/85)";
                deny.conditions.any = [
                  { key = "{{ request.object.spec.hostNetwork }}"; operator = "Equals"; value = true; }
                  { key = "{{ request.object.spec.hostPID }}"; operator = "Equals"; value = true; }
                  { key = "{{ request.object.spec.hostIPC }}"; operator = "Equals"; value = true; }
                  { key = "{{ request.object.spec.volumes[?hostPath] | length(@) }}"; operator = "GreaterThan"; value = 0; }
                  { key = "{{ request.object.spec.containers[?securityContext.privileged] | length(@) }}"; operator = "GreaterThan"; value = 0; }
                ];
              };
            }
            {
              name = "require-scoped-service-account";
              match.any = [{ resources = { kinds = [ "Pod" ]; }; namespaces = [ "ctx-*" ]; }];
              validate = {
                message = "Context workloads must use a context-scoped ServiceAccount, never default";
                deny.conditions.any = [
                  { key = "{{ request.object.spec.serviceAccountName }}"; operator = "AnyIn"; value = [ "" "default" ]; }
                ];
              };
            }
            {
              name = "disallow-cross-context-secret-reference";
              match.any = [{ resources = { kinds = [ "Pod" ]; }; namespaces = [ "ctx-*" ]; }];
              validate = {
                message = "Context workloads may only reference scoped secrets in their own context namespace";
                deny.conditions.any = [
                  { key = "{{ request.object.spec.volumes[?secret.secretName] | [].secret.secretName }}"; operator = "AnyNotIn"; value = [ "ctx-{{ request.namespace }}-sops" "ctx-{{ request.namespace }}-oidc" ]; }
                  { key = "{{ request.object.spec.containers[].env[?valueFrom.secretKeyRef.name] | [].env[].valueFrom.secretKeyRef.name }}"; operator = "AnyNotIn"; value = [ "ctx-{{ request.namespace }}-sops" "ctx-{{ request.namespace }}-oidc" ]; }
                ];
              };
            }
            {
              name = "disallow-context-cluster-rolebinding";
              match.any = [{ resources = { kinds = [ "ClusterRoleBinding" ]; }; }];
              validate = {
                message = "Context identities may not bind cluster-wide authority";
                deny.conditions.any = [
                  { key = "{{ request.object.subjects[?kind=='ServiceAccount'].namespace }}"; operator = "AnyIn"; value = [ "ctx-private" "ctx-business" "ctx-shared-profiles" "ctx-operator" "ctx-egress" "ctx-ingress" ]; }
                ];
              };
            }
          ];
        };
      })
      (man "platform/operator-p000-tests-configmap.yaml" {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = {
          name = "operator-p000-tests";
          namespace = "ctx-operator";
          labels."autopersist.io/context" = "operator";
          labels."autopersist.io/site" = site;
        };
        data."run.py" = builtins.readFile ../../../agent-queue/incluster-p000-tests.py;
      })
      (man "platform/operator-p000-tests-job.yaml" {
        apiVersion = "batch/v1";
        kind = "Job";
        metadata = {
          name = "operator-p000-tests";
          namespace = "ctx-operator";
          labels = {
            "autopersist.io/context" = "operator";
            "autopersist.io/site" = site;
            "autopersist.io/environment" = env;
          };
        };
        spec = {
          backoffLimit = 0;
          template.metadata.labels = {
            "autopersist.io/context" = "operator";
            "autopersist.io/site" = site;
          };
          template.spec = {
            restartPolicy = "Never";
            serviceAccountName = "ctx-ctx-operator-runner";
            automountServiceAccountToken = false;
            securityContext.runAsNonRoot = true;
            nodeSelector = { "autopersist.io/site" = site; };
            containers = [
              {
                name = "p000-tests";
                image = "registry.internal/autopersist/operator-tests@pinned-by-supply-layer";
                imagePullPolicy = "IfNotPresent";
                command = [ "python3" "/tests/run.py" ];
                env = [
                  { name = "AUTOPERSIST_ENVIRONMENT"; value = env; }
                  { name = "AUTOPERSIST_SITE"; value = site; }
                ];
                securityContext = {
                  allowPrivilegeEscalation = false;
                  readOnlyRootFilesystem = true;
                  capabilities.drop = [ "ALL" ];
                };
                volumeMounts = [
                  { name = "tests"; mountPath = "/tests"; readOnly = true; }
                  { name = "tmp"; mountPath = "/tmp"; }
                ];
              }
            ];
            volumes = [
              { name = "tests"; configMap.name = "operator-p000-tests"; }
              { name = "tmp"; emptyDir.medium = "Memory"; }
            ];
          };
        };
      })
    ];

  egressManifests = { realization, env, site }:
    let
      egressNs = realization.egress.namespace or "ctx-egress";
      egressPort = realization.egress.port or 3128;
      allowlistSecret = realization.egress.allowlistSecret or "context-egress-allowlist";
    in
    [
      (man "platform/egress-proxy-namespace.yaml" {
        apiVersion = "v1";
        kind = "Namespace";
        metadata = {
          name = egressNs;
          labels = {
            "pod-security.kubernetes.io/enforce" = "restricted";
            "autopersist.io/site" = site;
            "autopersist.io/environment" = env;
            "autopersist.io/purpose" = "egress-proxy";
          };
        };
      })
      (man "platform/egress-proxy-sa.yaml" {
        apiVersion = "v1";
        kind = "ServiceAccount";
        metadata = { name = "context-egress-proxy"; namespace = egressNs; };
      })
      (man "platform/egress-proxy-cm.yaml" {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = { name = "context-egress-proxy-config"; namespace = egressNs; };
        data = {
          port = toString egressPort;
          allowlistSecret = allowlistSecret;
          failClosed = "true";
          auditLog = "stdout";
          proxy = "explicit-http-connect";
          site = site;
          environment = env;
          note = "Egress destinations are materialized at runtime from SOPS allowlist; missing/invalid allowlist fails closed; prod requires decoupled supply layer (URS-83).";
        };
      })
      (man "platform/egress-proxy-deploy.yaml" {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata = { name = "context-egress-proxy"; namespace = egressNs; };
        spec = {
          replicas = 2;
          selector.matchLabels.app = "context-egress-proxy";
          template.metadata.labels = {
            app = "context-egress-proxy";
            "autopersist.io/context" = "egress-proxy";
          };
          template.spec = {
            serviceAccountName = "context-egress-proxy";
            automountServiceAccountToken = false;
            nodeSelector = { "autopersist.io/site" = site; };
            securityContext.runAsNonRoot = true;
            containers = [
              {
                name = "egress-proxy";
                image = realization.egressImage or "registry.internal/autopersist/egress-proxy@pinned-by-supply-layer";
                imagePullPolicy = "IfNotPresent";
                ports = [{ containerPort = egressPort; }];
                securityContext = {
                  allowPrivilegeEscalation = false;
                  readOnlyRootFilesystem = true;
                  capabilities.drop = [ "ALL" ];
                };
                volumeMounts = [{ name = "config"; mountPath = "/etc/egress-proxy"; readOnly = true; }];
              }
            ];
            volumes = [{ name = "config"; configMap.name = "context-egress-proxy-config"; }];
          };
        };
      })
      (man "platform/egress-proxy-netpol.yaml" {
        apiVersion = "networking.k8s.io/v1";
        kind = "NetworkPolicy";
        metadata = { name = "context-egress-proxy-deny"; namespace = egressNs; };
        spec = {
          podSelector.matchLabels.app = "context-egress-proxy";
          policyTypes = [ "Ingress" "Egress" ];
        };
      })
    ];

  ingressManifests = { realization, env, site }:
    let
      ingressNs = realization.ingress.namespace or "ctx-ingress";
      ingressSa = realization.ingress.serviceAccount or "ctx-ingress-gateway";
    in
    [
      (man "platform/ingress-gateway-namespace.yaml" {
        apiVersion = "v1";
        kind = "Namespace";
        metadata = {
          name = ingressNs;
          labels = {
            "pod-security.kubernetes.io/enforce" = "restricted";
            "autopersist.io/site" = site;
            "autopersist.io/environment" = env;
            "autopersist.io/purpose" = "context-ingress";
          };
        };
      })
      (man "platform/ingress-gateway-sa.yaml" {
        apiVersion = "v1";
        kind = "ServiceAccount";
        metadata = { name = ingressSa; namespace = ingressNs; };
      })
    ];

in
{
  render = { realization, environment, site }:
    let
      r = requireRealization realization;
      ctxManifests = lib.concatMap
        (ctx: mkContextManifests {
          realization = r;
          env = environment;
          site = site;
          ctx = ctx;
        })
        r.contexts;
      all = clusterManifests { realization = r; env = environment; site = site; }
        ++ ingressManifests { realization = r; env = environment; site = site; }
        ++ egressManifests { realization = r; env = environment; site = site; }
        ++ ctxManifests;
    in
    {
      manifests = builtins.listToAttrs all;
      summary = {
        schemaRevision = r.schemaRevision;
        artifactIdentity = r.artifactIdentity;
        environment = environment;
        site = site;
        contexts = map (c: c.name) r.contexts;
        namespaces = map (c: c.ns) r.contexts;
        defaultDeny = true;
        crossSiteDefaultDeny = true;
        manifestCount = builtins.length all;
      };
    };
}
