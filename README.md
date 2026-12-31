# OpenVPN post-quantum server

Installer and management script for an OpenVPN server with post-quantum authentication and key exchange.

- OpenVPN 2.7 and OpenSSL 3.5 or later
- TCP only, TLS 1.3 only, TLS_AES_256_GCM_SHA384; data channel AES-256-GCM
- ML-DSA-87 CA, server and client certificates, managed directly with `openssl` (Easy-RSA 3.2.x cannot issue ML-DSA certificates)
- Hybrid ML-KEM key exchange via `tls-groups SecP384r1MLKEM1024:X25519MLKEM768:X25519`
- Control channel protected with `tls-crypt`
- `dh none` (TLS 1.3 does not use DH parameters)

Based on [Nyr/openvpn-install](https://github.com/Nyr/openvpn-install).

## Requirements

- A systemd Linux server: Ubuntu 22.04+ or Debian, or a RHEL-compatible / Fedora system. Tested on Ubuntu 26.04.
- OpenVPN 2.7.x and OpenSSL 3.5 or later on the server. The distribution must provide these versions.
- `/dev/net/tun`, root access, and a reachable TCP port. By default the server listens on TCP 1194 and clients connect to TCP 443; adjust `PUBLIC_PORT` or forward the port on your router.

## Tested clients

| Client | Notes |
| --- | --- |
| OpenVPN 2.7.x on Windows | Uses the generated profile as is. Negotiated `SecP384r1MLKEM1024`. |
| OpenVPN 2.7.x on Linux (NetworkManager-openvpn) | Requires the system OpenVPN to be linked against OpenSSL 3.5+. Import the `.ovpn` file into NetworkManager. |
| OpenVPN Connect for Android 3.7.3+ | Remove the `tls-groups` line from the profile before importing. The client then negotiates `X25519MLKEM768`. |

To remove the line for Android:

```bash
sudo sed -i '/^tls-groups /d' /root/openvpn-clients/android-phone.ovpn
```

## Install

Set the configuration variables near the top of `ovpn.sh`, or pass them through the environment:

| Variable | Default | Meaning |
| --- | --- | --- |
| `PUBLIC_HOST` | `vpn.example.com` | Hostname clients connect to |
| `PUBLIC_PORT` | `443` | TCP port clients connect to |
| `OUTPUT_DIR` | `/root/openvpn-clients` | Directory for generated profiles |
| `OUTPUT_USER` | `root` | Owner of generated profiles (mode 600) |
| `VPN_SUBNET` | `10.8.0.0` | Tunnel /24 network |
| `DNS1`, `DNS2` | `192.0.2.53`, `192.0.2.54` | DNS servers pushed to clients; replace with real resolvers |
| `DNS_DOMAIN` | `example.com` | Search domain pushed to clients |

```bash
sudo PUBLIC_HOST=vpn.example.com DNS1=192.0.2.10 DNS2=192.0.2.11 bash ovpn.sh
```

If `/etc/openvpn/server/server.conf` does not exist, the script installs the server, creates the PKI, enables IP forwarding and NAT, and generates the first client profile. Otherwise it opens the management menu.

The installer saves the client host in `/etc/openvpn/server/client-common.txt`. For a new profile with a different host, either edit that file or run `sudo PUBLIC_HOST=vpn.example.com bash ovpn.sh`.

## Menu usage

Run `sudo bash ovpn.sh`.

1. **Add a new client**: enter a unique name (letters, digits, `_` and `-`). An ML-DSA-87 certificate is issued and a self-contained profile is saved to `OUTPUT_DIR/<name>.ovpn`. The profile contains a private key and the shared tls-crypt key; transfer it securely and never commit it to a repository.
2. **Revoke an existing client**: choose the client number. The certificate is marked revoked and a new CRL is generated. Then enforce it with `sudo systemctl restart openvpn-server@server`.

3. **Show existing clients**: lists valid clients.
4. **Remove OpenVPN**: disables the service and deletes `/etc/openvpn/server`, including the PKI.
5. **Exit**.

## PKI layout

```text
/etc/openvpn/server/
  server.conf
  client-common.txt       # template for client profiles
  ca.crt                  # active copies used by the server
  server.crt
  server.key
  tc.key                  # tls-crypt key, shared by all clients
  crl.pem                 # CRL read by the server (owned by nobody, mode 600)
  ipp.txt                 # persistent client tunnel addresses
  pki/                    # mode 700, root only
    openssl-ca.cnf        # configuration for openssl ca
    ca.crt
    crl.pem
    index.txt             # certificate database
    serial
    private/              # CA, server and client keys
    issued/               # certificates named <client>.crt and <serial>.pem
    reqs/                 # temporary CSRs
```

Certificates and CRLs are valid for 3650 days (`CERT_DAYS` in the script).

### Revocation and CRL

`index.txt` uses the OpenSSL certificate database format: each line starts with `V` (valid) or `R` (revoked). Revoking a client runs `openssl ca -revoke`, marks its entry `R`, generates a new CRL with `openssl ca -gencrl`, and installs it as `/etc/openvpn/server/crl.pem`.

The server checks every client certificate because of `crl-verify crl.pem`. OpenVPN reads the CRL when it starts, so restart the service after revoking. Revoked clients no longer appear in the list, but their records remain in the database.

Check a certificate manually:

```bash
sudo openssl verify -CAfile /etc/openvpn/server/ca.crt -crl_check -CRLfile /etc/openvpn/server/crl.pem /etc/openvpn/server/pki/issued/client1.crt
sudo openssl crl -in /etc/openvpn/server/crl.pem -noout -issuer -nextupdate
```

## Migrating from an existing EC / Easy-RSA install

This is a clean cutover. Old profiles stop working as soon as the server switches.

1. Upgrade clients to supported versions (see above).
2. Take a VM snapshot or other full backup, then back up the files:

   ```bash
   sudo install -d -m 700 /root/openvpn-backup
   sudo tar -C / -czpf /root/openvpn-backup/etc-openvpn.tgz etc/openvpn
   sudo cp -a /path/to/ovpn.sh /root/openvpn-backup/ovpn.sh.old
   ```

3. Preserve any custom `/etc/openvpn/server/server.conf` settings, such as the listening address, port, tunnel subnet and pushed DNS, and any persistent address file (`ipp.txt`).
4. Stop the service and move the existing configuration aside:

   ```bash
   sudo systemctl stop openvpn-server@server
   sudo mv /etc/openvpn/server /root/openvpn-backup/server.old
   ```

5. Run the new `ovpn.sh` to create the new PKI and server configuration. Reapply custom settings and `ipp.txt`, then restart.
6. Issue a new profile for every device, remove the old profiles from the devices, and import the new ones.
7. Verify with `sudo journalctl -u openvpn-server@server`. The client log should show an ML-DSA-87 peer certificate.

If you keep an existing server configuration instead, use `server.conf.example` and `client-common.txt.example` as references.

## Rollback

```bash
sudo systemctl stop openvpn-server@server
sudo rm -rf /etc/openvpn
sudo tar -C / -xzpf /root/openvpn-backup/etc-openvpn.tgz
sudo cp -a /root/openvpn-backup/ovpn.sh.old /path/to/ovpn.sh
sudo systemctl start openvpn-server@server
```

Alternatively restore the VM snapshot. Devices will need their old profiles again, so keep copies until the migration is confirmed.

## Known limitations

- All clients must support ML-DSA-87 certificates. Older clients cannot connect.
- Profiles are about 30 KB because ML-DSA-87 keys and signatures are large.
- The `tls-groups` list includes classical `X25519` as a fallback. Remove it from both the server and the client template to require hybrid key exchange.
- The tls-crypt key is shared by all clients. Replacing it requires redistributing every profile.
- Revocation requires a server restart and does not immediately apply to the running process.
- Only TCP is supported, matching the script's design.
- The first line of `index.txt` is assumed to be the server certificate and is skipped when listing clients.
- CA, server and client private keys are stored unencrypted; keep the root filesystem and backups secure.

## License

MIT. See [LICENSE](LICENSE). Original work copyright (c) 2013 Nyr.
