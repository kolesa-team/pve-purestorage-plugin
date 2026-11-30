# Configuration

> [!TIP]
> If you are using a cluster setup - this step needs to be executed only on one node of the cluster - corosync will do the rest for you.

After installing the plugin, you need to configure Proxmox VE to use it. Proxmox VE 9.3 and newer list the storage type in the Add menu of Datacenter → Storage, with a dialog built from the plugin schema. Older versions have no dialog for custom storage plugins: open a shell and add the storage with `pvesm`, which works on every version:

```bash
pvesm add purestorage <storage_id> \
   --nodes <proxmox_node_list> \
   --address https://<purestorage_fqdn_or_ip> \
   --token <purestorage_api_token> \
   --vgname <purestorage_volume_group_name> \
   --hgsuffix <purestorage_host_suffix> \
   --content images
```

The plugin keeps the token in `/etc/pve/priv/purestorage/<storage_id>.pw`, which only root can read, and writes a copy to `/etc/pve/storage.cfg` for older plugin versions; that copy is deprecated, see [API token in storage.cfg (deprecated)](#api-token-in-storagecfg-deprecated). Change the token with `pvesm set <storage_id> --token <purestorage_api_token>`.

The entry that `pvesm add` creates looks like this. A storage written by hand into `/etc/pve/storage.cfg` gets no token file: the plugin reads its token from `storage.cfg` and logs that this is deprecated.

```text
purestorage: <storage_id>
  nodes <proxmox_node_list>
  address https://<purestorage_fqdn_or_ip>
  token <purestorage_api_token>
  vgname <purestorage_volume_group_name>
  hgsuffix <purestorage_host_suffix>
  content images
```

## Parameters

| Parameter | Description |
| --------- | ----------- |
| storage_id | The storage identifier (name under which it will appear in the Storage list) |
| nodes | (`optional`) A comma-separated list of Proxmox node names. Use this parameter to limit the plugin to specific nodes in your cluster. If omitted, the storage is available to all nodes. |
| address | The URL or IP address of the Pure Storage API endpoint. Ensure that the Proxmox VE nodes can reach this address over the network. For high availability or Active Cluster configuration (experimental), you can specify multiple arrays separated by commas (e.g., `https://array1.example.com,https://array2.example.com`). When multiple arrays are specified, the plugin automatically connects volumes to hosts on all arrays. Change it with `pvesm set <storage_id> --address ...` or in the web UI only for a new name or address of the same array, or to add the second array of an Active Cluster: volumes of the storage that the new address does not have stop working. Give the token of each array in the same command (`--token token1,token2`): the plugin refuses an address list and a token list of different lengths, and an empty entry in either. |
| token | The API token used for authentication with the Pure Storage array. This token must have sufficient permissions to create and manage volumes. For multiple arrays, specify tokens separated by commas in the same order as addresses. Each token must have permissions for its corresponding array. Required, it cannot be deleted. Kept in `/etc/pve/priv/purestorage/<storage_id>.pw`, with a deprecated copy in `storage.cfg`, see [API token in storage.cfg (deprecated)](#api-token-in-storagecfg-deprecated). |
| vgname | (`optional`, conflicts with `podname`) The volume group name where virtual disks will be stored. This should match the configuration on your Pure Storage array. |
| podname | (`optional`, conflicts with `vgname`) The pod name where virtual disks will be stored. This should match the configuration on your Pure Storage array. |
| vnprefix | (`optional`) The prefix to prepend to name of virtual disks. |
| hgsuffix | (`optional`) A suffix that is appended to the hostname when the plugin interacts with the Pure Storage array. This can help differentiate hosts if necessary. |
| content | Specifies the types of content that can be stored. Use `images` for QEMU VM disks. Add `rootdir` (e.g. `images,rootdir`) to allow LXC root volumes on the same pool; see [Linux containers (LXC)](#linux-containers-lxc). |
| protocol | (`optional`, default is `iscsi`) Specifies the storage protocol (`iscsi`, `fc`). |
| check_ssl | (`optional`, default is `no`) Verify the server's TLS certificate. Set to `yes` to enable SSL certificate verification. |
| token_ttl | (`optional`, default is `3600`) Session token time-to-live in seconds. The plugin caches the API session tokens in `/etc/pve/priv/purestorage/` and refreshes them at 80% of the TTL; see [architecture](architecture.md#authentication-and-token-cache). |
| debug | (`optional`, default is `0`) Debug level 0 to 3 (off, basic, verbose, trace); `PURESTORAGE_DEBUG` is the fallback when it is not set. See [troubleshooting](troubleshooting.md#debug-logging). |
| pgroup_sync | (`optional`, default is `no`) Import Pure protection-group snapshots into QEMU VM snapshot trees. Off by default. See [Protection-group snapshot sync](#protection-group-snapshot-sync). |
| pgroup_sync_interval | (`optional`, default is `60`) Minimum seconds between protection-group snapshot sync runs (minimum 30). Only used when `pgroup_sync` is enabled. |

> **_NOTE:_** Ensure that the token and other sensitive information are kept secure and not exposed publicly.

Active Cluster (multiple arrays, experimental): list the addresses and the tokens in the same order, and the plugin connects every volume to the host on all arrays:

```bash
pvesm add purestorage pure-cluster \
   --address https://array1.example.com,https://array2.example.com \
   --token token1,token2 \
   --vgname pure_vg \
   --content images
```

## API token in storage.cfg (deprecated)

Older plugin versions read the token only from `/etc/pve/storage.cfg`: a node with such a version cannot load a section without a token, and then its `pvesm status` fails with `storage '<storage_id>' does not exist` and every change of the storage configuration on it fails with `unknown section type ''`. This version writes the token to both `/etc/pve/priv/purestorage/<storage_id>.pw` and `storage.cfg` when a storage is added and when its token is set, so nodes with either version work with every storage of the cluster. The copy in `storage.cfg` is deprecated: a future version stops writing it.

A storage added by an older version has no token file: the plugin reads the token from `storage.cfg` and logs once per storage and process that this is deprecated. Set the token again to create the file; the copy in `storage.cfg` stays, so older nodes keep working:

```bash
pvesm set <storage_id> --token <purestorage_api_token>
```

In a cluster with older versions, add a storage, change its token and remove it only on a node that runs this version. This version reads the token file first. An older version cannot change the token with `pvesm set` (it is fixed there), but a token changed by editing `storage.cfg` by hand reaches only the copy, and nodes with this version keep logging in with the old token from the file (HTTP 401 once it is no longer valid). An older version also leaves the token file behind when it removes a storage, and that file then shadows the token of a storage added again under the same id.

While the copy exists, the token can be read wherever `storage.cfg` can: by the `www-data` group, through the storage API (`pvesh get /storage/<storage_id>`) and in the output of `pvereport`, whose redaction does not hide it.

## Linux containers (LXC)

The plugin exposes the Proxmox `rootdir` content type, so a storage can host LXC root filesystems as raw volumes next to `images` (QEMU disks): set `content images,rootdir`. LXC uses the same allocation and device path logic as VM disks. Support is best-effort and community-tested: validate create, resize and delete for your workloads on a real array before relying on it in production. If you only need QEMU VMs, keep `content images`.

## Protection-group snapshot sync

Pure protection-group snapshots (for example `pgroup-auto.277`) are **not** imported into the Proxmox VM snapshot tree unless you turn this on. The feature is QEMU-only; LXC/`rootdir` volumes are skipped.

Enable it on a storage, with an optional interval (seconds, minimum 30, default 60):

```text
pvesm set <storage_id> --pgroup_sync 1 --pgroup_sync_interval 60
```

Imported names replace `.` and `:` with `-` (for example `pgroup-auto-277`; a group in a pod, `POD::GROUP.SUFFIX`, becomes `POD--GROUP-SUFFIX`). Delete those snapshots on the Pure protection group, not from the Proxmox UI: when the snapshot is gone from the array, the sync removes its entry from the VM config and moves the parent references that pointed at it.

A snapshot of the user that already has the name is never taken over: the group is imported under `<name>-<snapshot time>` (cut so that the name is at most 40 characters, the limit of Proxmox). A clone (`qm clone --snapname`) and a rollback restore from the exact snapshot of the array. How the sync keeps the entries is in [architecture](architecture.md#protection-group-snapshot-sync).
