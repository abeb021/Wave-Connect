{ pkgs ? import <nixpkgs> {} }:

pkgs.mkShell {
  buildInputs = with pkgs; [
    minikube
    kubectl
    kubernetes-helm
  ];

  shellHook = ''
    echo "⚡ Welcome to your NixOS Minikube Sandbox! ⚡"
    rebuild() {
      local services="''${@:-gateway-service auth-service chat-service feed-service profile-service}"
      
      eval $(minikube docker-env)
      
      for svc in $services; do
        echo "==> Building $svc..."
        docker build -f "$svc/Dockerfile" -t "$svc:v1" . || return 1
      done

      echo "==> Restarting..."
      minikube kubectl -- rollout restart deployment $services
    }
  '';
}