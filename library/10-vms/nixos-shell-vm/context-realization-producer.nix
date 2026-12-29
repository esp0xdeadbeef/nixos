{ lib }:

# FS-990/FS-991: normalize site workload-context intent + realization inventory
# into one validated realization artifact. Downstream k3s rendering consumes
# only this artifact; raw intent/inventory are never passed to the renderer.
let
  fail = msg: throw "context-realization: ${msg}";

  requireAttr = set: name: label: if builtins.isAttrs set && set ? ${name} then set.${name} else fail "${label} missing '${name}'";

  isStrList = v: builtins.isList v && builtins.all builtins.isString v;

  # Minimal IPv4 CIDR overlap check (sufficient for context prefix disjointness).
  parseIpv4 = s:
    let parts = lib.splitString "." s;
    in if builtins.length parts != 4 then null
    else if !(builtins.all (p: builtins.match "[0-9]+" p != null) parts) then null
    else builtins.foldl' (acc: p: acc * 256 + lib.toInt p) 0 parts;
  ipv4Cidr = cidr:
    let
      parts = lib.splitString "/" cidr;
      base = parseIpv4 (builtins.head parts);
      len = if builtins.length parts == 2 then lib.toInt (builtins.elemAt parts 1) else 32;
      size = lib.foldl' (a: _: a * 2) 1 (lib.range 1 (32 - len));
    in
    if base == null || len < 0 || len > 32 then fail "invalid IPv4 prefix '${cidr}'"
    else { start = base - (lib.mod base size); end = base - (lib.mod base size) + size - 1; };
  ipv4Overlap = a: b:
    let x = ipv4Cidr a; y = ipv4Cidr b;
    in x.start <= y.end && y.start <= x.end;

  ipv6Prefix = cidr:
    let
      parts = lib.splitString "/" cidr;
      len = if builtins.length parts == 2 then lib.toInt (builtins.elemAt parts 1) else 128;
    in
    lib.toLower (builtins.head parts) + "/" + toString len;
  ipv6Overlap = a: b: ipv6Prefix a == ipv6Prefix b; # conservative exact overlap; duplicates always fail

  validateCidr = cidr:
    if lib.hasInfix ":" cidr then ipv6Prefix cidr
    else let _ = ipv4Cidr cidr; in cidr;

  contextKinds = [ "platform" "client-sandbox" ];
  allowedActions = [ "allow" "deny" ];
  allowedSites = [ "neon" "cobalt" ];

  requiredNetworkTrafficClasses = [ "cluster-api" "context-egress-proxy" "context-backup" ];

  normalize = { site, intent, inventory, clientContexts ? [ ], environment ? "testing" }:
    let
      siteLabel = "site ${site}";
      _siteCheck = if builtins.elem site allowedSites then true else fail "unknown site '${site}'";
      seg = requireAttr intent "contextSegmentation" siteLabel;
      segSchema = requireAttr seg "schema" "${siteLabel}.contextSegmentation";
      _segSchema =
        if segSchema == "gamp-workload-context-intent-v1" then true
        else fail "${siteLabel}: unsupported contextSegmentation schema '${segSchema}'";
      zones = requireAttr seg "zones" "${siteLabel}.contextSegmentation";
      trafficClasses = requireAttr seg "trafficClasses" "${siteLabel}.contextSegmentation";
      _trafficList =
        if isStrList trafficClasses && trafficClasses != [ ] then true
        else fail "${siteLabel}: contextSegmentation.trafficClasses must be a non-empty string list";
      contextsRaw = requireAttr seg "contexts" "${siteLabel}.contextSegmentation";
      relationsRaw = requireAttr seg "siteRelations" "${siteLabel}.contextSegmentation";
      _contextsList =
        if builtins.isList contextsRaw && contextsRaw != [ ] then true
        else fail "${siteLabel}: contextSegmentation.contexts must be a non-empty list";
      _relationsList =
        if builtins.isList relationsRaw then true
        else fail "${siteLabel}: contextSegmentation.siteRelations must be a list";

      declaredTraffic = map (t: t.name or "") (
        (requireAttr (intent.communicationContract or { }) "trafficTypes" siteLabel)
      );
      _requiredTraffic = builtins.all (name: builtins.elem name declaredTraffic) requiredNetworkTrafficClasses
        || fail "${siteLabel}: missing declared network traffic classes ${builtins.toJSON (lib.filter (n: !(builtins.elem n declaredTraffic)) requiredNetworkTrafficClasses)}";

      tenantPrefixes = lib.listToAttrs (map
        (p: {
          name = p.name;
          value = {
            ipv4 = p.ipv4 or null;
            ipv6 = p.ipv6 or null;
          };
        })
        (builtins.filter (p: (p.kind or null) == "tenant") (intent.ownership.prefixes or [ ])));

      overlayNames = map (o: o.name or "") (intent.transport.overlays or [ ]);
      _overlayNames = if overlayNames != [ ] then true else fail "${siteLabel}: no modeled overlays";

      validateContext = c:
        let
          name = requireAttr c "name" "${siteLabel}.context";
          _kind =
            if builtins.elem (c.kind or "") contextKinds then true
            else fail "${siteLabel}: context '${name}' invalid kind '${c.kind or ""}'";
          _zone =
            if builtins.elem (c.zone or "") zones then true
            else fail "${siteLabel}: context '${name}' unknown zone '${c.zone or ""}'";
          _tc =
            if builtins.elem (c.trafficClass or "") trafficClasses then true
            else fail "${siteLabel}: context '${name}' unknown trafficClass '${c.trafficClass or ""}'";
          tenant = requireAttr c "tenant" "${siteLabel}.context.${name}";
          tprefix = tenantPrefixes.${tenant} or (fail "${siteLabel}: context '${name}' references unknown tenant '${tenant}'");
          _p4 = if tprefix.ipv4 != null then validateCidr tprefix.ipv4 else fail "${siteLabel}: tenant '${tenant}' has no ipv4 prefix";
          _p6 = if tprefix.ipv6 != null then validateCidr tprefix.ipv6 else fail "${siteLabel}: tenant '${tenant}' has no ipv6 prefix";
          _egress =
            if builtins.elem (c.egress or "") [ "proxy" "none" ] then true
            else fail "${siteLabel}: context '${name}' invalid egress '${c.egress or ""}'";
          _ingress =
            if builtins.elem (c.ingress or "") [ "edge" "operator" "none" ] then true
            else fail "${siteLabel}: context '${name}' invalid ingress '${c.ingress or ""}'";
          _valid = builtins.deepSeq [ _kind _zone _tc _p4 _p6 _egress _ingress ] true;
        in
        {
          inherit name tenant;
          kind = c.kind;
          zone = c.zone;
          trafficClass = c.trafficClass;
          egress = c.egress;
          ingress = c.ingress;
          prefix4 = tprefix.ipv4;
          prefix6 = tprefix.ipv6;
          inherit _valid;
        };

      contexts = map validateContext contextsRaw;
      contextNames = map (c: c.name) contexts;
      _uniqueContexts =
        if builtins.length (lib.unique contextNames) == builtins.length contextNames then true
        else fail "${siteLabel}: duplicate context name";

      # Prefix overlap across contexts (same site) fails closed.
      prefixPairs = lib.concatMap (a: map (b: { inherit a b; }) contexts) contexts;
      _noOverlap = builtins.all
        (p:
          p.a.name == p.b.name
            || (!(lib.hasInfix ":" p.a.prefix4) && !(lib.hasInfix ":" p.b.prefix4) && !ipv4Overlap p.a.prefix4 p.b.prefix4)
            || !(ipv6Overlap p.a.prefix6 p.b.prefix6)
        )
        prefixPairs || fail "${siteLabel}: context prefixes overlap";

      invProfiles = requireAttr inventory "contextProfiles" siteLabel;
      profSchema = requireAttr invProfiles "schema" "${siteLabel}.contextProfiles";
      _profSchema =
        if profSchema == "gamp-workload-context-profile-v1" then true
        else fail "${siteLabel}: unsupported contextProfiles schema '${profSchema}'";
      profiles = requireAttr invProfiles "contexts" "${siteLabel}.contextProfiles";

      validateProfile = c:
        let
          p = profiles.${c.name} or (fail "${siteLabel}: inventory contextProfiles missing context '${c.name}'");
          ns = requireAttr p "namespace" "${siteLabel}.contextProfiles.${c.name}";
          vlan = requireAttr p "vlan" "${siteLabel}.contextProfiles.${c.name}";
          overlay = requireAttr p "overlay" "${siteLabel}.contextProfiles.${c.name}";
          domainKey = requireAttr p "domainSecretKey" "${siteLabel}.contextProfiles.${c.name}";
          psa = p.psa or "restricted";
          _psa =
            if builtins.elem psa [ "restricted" "baseline" ] then true
            else fail "${siteLabel}: context '${c.name}' unsafe PSA '${psa}'";
          _vlan =
            if builtins.isInt vlan && vlan > 0 && vlan < 4095 then true
            else fail "${siteLabel}: context '${c.name}' invalid vlan";
          _overlay =
            if builtins.elem overlay overlayNames then true
            else fail "${siteLabel}: context '${c.name}' unknown overlay '${overlay}'";
          _backup =
            if builtins.isAttrs (p.backup or null) && (p.backup.enabled or false) && (p.backup.encrypted or false) then true
            else fail "${siteLabel}: context '${c.name}' backup must be declared enabled+encrypted";
          _clientTemplate =
            if c.name == "client" then
              let template = requireAttr p "namespaceTemplate" "${siteLabel}.contextProfiles.client";
              in if builtins.isString template && lib.hasInfix "{id}" template then true
              else fail "${siteLabel}: client context needs namespaceTemplate with {id}"
            else true;
          _valid = builtins.deepSeq [ _psa _vlan _overlay _backup _clientTemplate ] true;
        in
        {
          inherit ns vlan overlay domainKey psa;
          storageGi = p.storageGi or 5;
          inherit _valid;
          backup = p.backup;
          namespaceTemplate = p.namespaceTemplate or null;
        };

      profiled = map (c: c // (validateProfile c)) contexts;
      _uniqueNamespaces =
        if builtins.length (lib.unique (map (c: c.ns) (builtins.filter (c: c.ns != null) profiled))) == builtins.length (builtins.filter (c: c.ns != null) profiled) then true
        else fail "${siteLabel}: duplicate context namespace";
      _uniqueVlans =
        if builtins.length (lib.unique (map (c: c.vlan) profiled)) == builtins.length profiled then true
        else fail "${siteLabel}: duplicate context vlan";

      # Dynamic client contexts must identify a project (never a flat invented name).
      validateClient = c:
        let
          id = requireAttr c "id" "${siteLabel}.clientContext";
          project = requireAttr c "projectId" "${siteLabel}.clientContext.${id}";
          _id =
            if builtins.isString id && builtins.match "[a-f0-9]{8,64}" id != null then true
            else fail "${siteLabel}: client context id must be hex (got '${toString id}')";
          _project =
            if (builtins.isString project || builtins.isInt project) then true
            else fail "${siteLabel}: client context '${id}' requires projectId";
          _noFlat =
            if c ? clientName && !(c ? projectId) then fail "${siteLabel}: flat clientName contexts are forbidden"
            else true;
          clientProf = profiles.client;
          template = clientProf.namespaceTemplate;
          ns = lib.replaceStrings [ "{id}" ] [ id ] template;
          _valid = builtins.deepSeq [ _id _project _noFlat ] true;
        in
        {
          name = "client-${id}";
          inherit _valid;
          contextKey = "client";
          kind = "client-sandbox";
          zone = "client-sandbox";
          trafficClass = "workload-exec";
          tenant = "client";
          egress = clientProf.egress or "proxy";
          ingress = "edge";
          prefix4 = null;
          prefix6 = null;
          ns = ns;
          vlan = clientProf.vlan;
          overlay = clientProf.overlay;
          domainKey = clientProf.domainSecretKey;
          psa = clientProf.psa;
          storageGi = clientProf.storageGi or 5;
          backup = clientProf.backup;
          namespaceTemplate = template;
          clientId = id;
          projectId = project;
        };
      clientProfiled = map validateClient clientContexts;
      _clientUnique =
        if builtins.length (lib.unique (map (c: c.name) clientProfiled)) == builtins.length clientProfiled then true
        else fail "${siteLabel}: duplicate dynamic client context";

      ctxNamesAll = contextNames ++ map (c: c.name) clientProfiled;

      normalizeRelation = r:
        let
          id = requireAttr r "id" "${siteLabel}.siteRelation";
          fromSite = requireAttr r "fromSite" "${siteLabel}.siteRelation.${id}";
          fromContext = requireAttr r "fromContext" "${siteLabel}.siteRelation.${id}";
          toSite = requireAttr r "toSite" "${siteLabel}.siteRelation.${id}";
          toContext = requireAttr r "toContext" "${siteLabel}.siteRelation.${id}";
          action = requireAttr r "action" "${siteLabel}.siteRelation.${id}";
          tc = requireAttr r "trafficClass" "${siteLabel}.siteRelation.${id}";
          _sites =
            if builtins.elem fromSite allowedSites && builtins.elem toSite allowedSites then true
            else fail "${siteLabel}: relation '${id}' unknown site";
          _action =
            if builtins.elem action allowedActions then true
            else fail "${siteLabel}: relation '${id}' invalid action '${action}'";
          _tc =
            if builtins.elem tc (trafficClasses ++ [ "any" ]) then true
            else fail "${siteLabel}: relation '${id}' unknown trafficClass '${tc}'";
          _from =
            if builtins.elem fromContext contextNames then true
            else fail "${siteLabel}: relation '${id}' unknown fromContext '${fromContext}'";
          _to =
            if builtins.elem toContext contextNames then true
            else fail "${siteLabel}: relation '${id}' unknown toContext '${toContext}'";
          _reason =
            if action == "deny" || (r ? reason && builtins.isString r.reason && r.reason != "") then true
            else fail "${siteLabel}: relation '${id}' allow requires an explicit reason";
          # fail closed on cross-context allow that widens private/business/operator payload access
          _noWiden =
            if action == "allow"
              && !(fromContext == "operator" && toContext == "shared-profiles")
              && fromContext != toContext
            then fail "${siteLabel}: relation '${id}' cross-context allow is not permitted"
            else true;
          _valid = builtins.deepSeq [ _sites _action _tc _from _to _reason _noWiden ] true;
        in
        {
          inherit id fromSite fromContext toSite toContext action tc;
          reason = r.reason or null;
          inherit site;
          inherit _valid;
        };

      relations = map normalizeRelation relationsRaw;
      _uniqueRelations =
        if builtins.length (lib.unique (map (r: r.id) relations)) == builtins.length relations then true
        else fail "${siteLabel}: duplicate site relation id";

      # Required default-deny posture: each payload context is explicitly denied
      # cross-site to its peer, and private/business/client remain isolated
      # within a site unless an explicit allowed relation was declared.
      hasCrossSiteDeny = c: d:
        builtins.any
          (r:
            r.fromSite == site && r.toSite != site && r.fromContext == c && r.toContext == d && r.action == "deny"
          )
          relations;
      hasSameSiteDeny = c: d:
        builtins.any
          (r:
            r.fromSite == site && r.toSite == site && r.fromContext == c && r.toContext == d && r.action == "deny"
          )
          relations;
      strictCross = lib.filter (c: builtins.elem c contextNames) [ "private" "business" "operator" "client" ];
      _crossSiteDeny =
        builtins.all (c: hasCrossSiteDeny c c) strictCross
        && builtins.all (p: hasSameSiteDeny p.from p.to) [
          { from = "private"; to = "business"; }
          { from = "business"; to = "private"; }
          { from = "client"; to = "private"; }
          { from = "private"; to = "client"; }
        ]
        || fail "${siteLabel}: missing explicit cross-site/cross-context context denial";

      ingressCfg = invProfiles.ingress or (fail "${siteLabel}: contextProfiles.ingress missing");
      egressCfg = invProfiles.egress or (fail "${siteLabel}: contextProfiles.egress missing");
      backupCfg = invProfiles.backup or (fail "${siteLabel}: contextProfiles.backup missing");
      _backupNoCifs =
        if (backupCfg.noLiveCrossSiteCifs or false) then true
        else fail "${siteLabel}: backup must forbid live cross-site CIFS";

      realizationCore = {
        schemaRevision = "gamp-workload-context-realization/v1";
        environment = environment;
        site = site;
        zones = zones;
        trafficClasses = trafficClasses;
        contexts = profiled ++ clientProfiled;
        siteRelations = relations;
        ingress = ingressCfg;
        egress = egressCfg;
        backup = backupCfg;
        policies = {
          defaultDeny = true;
          crossSiteDefaultDeny = true;
          psa = "restricted";
          allowHostAccess = false;
          hostPath = false;
          crossContextReferences = false;
          rawIntentConsumed = false;
        };
        provenance = {
          producer = "context-realization-producer";
          source = "intent+inventory";
          sourceSite = site;
        };
      };
      artifactIdentity = builtins.hashString "sha256" (builtins.toJSON realizationCore);
      allChecks = [
        _siteCheck
        _segSchema
        _trafficList
        _contextsList
        _relationsList
        _requiredTraffic
        _overlayNames
        _noOverlap
        _uniqueContexts
        _profSchema
        _uniqueNamespaces
        _uniqueVlans
        _clientUnique
        _uniqueRelations
        _crossSiteDeny
        _backupNoCifs
      ];
      final = realizationCore // {
        inherit artifactIdentity;
        validation = {
          valid = true;
          schemaRevision = "gamp-workload-context-realization/v1";
        };
      };
    in
    builtins.deepSeq [ allChecks profiled clientProfiled relations realizationCore ] final;

in
{
  inherit normalize;
  produce = args: normalize args;
}
