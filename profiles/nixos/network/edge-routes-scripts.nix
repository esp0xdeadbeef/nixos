{ pkgs }:
pkgs.runCommand "edge-routes-scripts" { } ''
  install -d -m 0755 $out
  install -m 0644 ${./edge_routes.py} $out/edge_routes.py
  install -m 0755 ${./render-context-routes.py} $out/render-context-routes.py
  install -m 0755 ${./render-edge-dns.py} $out/render-edge-dns.py
''
