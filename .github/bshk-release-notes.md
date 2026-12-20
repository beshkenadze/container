Apple Container 1.8.0 with the ContainerStack fork's Kubernetes commands and storage fixes.

### Kubernetes

- Use `container cluster stop` and `container cluster start` to stop and resume a cluster. A stop ends with a forced kill, followed by a disk unmount. Nodes created with `--rm` are removed.
- Multi-node clusters created before 1.7.1-bshk.3 may lack a stable control-plane endpoint. Back up their data before stopping them.
- Node setup checks for existing firewall rules and falls back to legacy iptables when needed. A restart reapplies the network settings without repeating the initial containerd setup.
- The package includes `cluster-shim` for `--shared-image-store`. The plugin writes kubeconfig files with owner-only permissions.
- If an interrupted start leaves a cluster running without pod networking, stop and start the cluster again.

### Storage and runtime

- New named volumes use ordered journaling by default. Existing volumes keep their current format.
- The fork retains its checks for names that differ only in case. An unreadable container directory is kept for recovery.
- Runtime plugins can release resources during container deletion and cleanup of disposable containers.
- The public `vminit` image is fetched anonymously first unless explicit registry credentials are supplied. If a Keychain lookup is needed, the request stops waiting after 60 seconds and reports the registry host.
- When macOS reports a Local Network denial, the runtime log identifies it as the reason a published port could not reach its container.

`container --version` reports `1.8.0`.
