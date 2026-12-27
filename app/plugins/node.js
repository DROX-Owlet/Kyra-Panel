import { lookup } from 'node:dns/promises';

export default ({ app, daemon }) => app.post('/api/plugins/node/setup', async (req, res) => {
  const bad = m => res.status(400).json({ error: m });
  const panel = new URL(process.env.PANEL_URL).hostname;
  const fqdn = String(req.body.fqdn || process.env.LOCAL_NODE || panel).trim().toLowerCase();
  const m = /^(\d{4,5})-(\d{4,5})$/.exec(req.body.ports || '25565-25575');
  const memory = Number(req.body.ram || 2048), disk = Number(req.body.disk || 20000);
  if (!/^[a-z0-9-]+(\.[a-z0-9-]+)+$/.test(fqdn) || !/[a-z]$/.test(fqdn)) return bad('Enter a domain like node2.example.com');
  if (!m || +m[1] < 1024 || +m[2] > 65535 || +m[2] < +m[1] || m[2] - m[1] >= 100) return bad('Ports: like 25565-25575, max 100');
  if (!(memory >= 512 && disk >= 1000)) return bad('RAM 512+ MB, disk 1000+ MB');
  const local = fqdn === (process.env.LOCAL_NODE || panel);
  const { address } = local && process.env.TUNNEL === '1' ? { address: '0.0.0.0' } : await lookup(fqdn, 4).catch(() => ({}));
  if (!address) return bad('Domain does not point to an IP yet');

  let node = (await daemon.admin('application/nodes?per_page=100')).data.find(n => n.attributes.fqdn === fqdn);
  if (!node) {
    let loc = (await daemon.admin('application/locations')).data[0];
    loc ||= await daemon.admin('application/locations', 'POST', { short: 'kyra', long: 'Kyra' });
    node = await daemon.admin('application/nodes', 'POST', { name: `kyra-${fqdn.split('.')[0]}`, location_id: loc.attributes.id, fqdn, scheme: 'https',
      memory, memory_overallocate: 0, disk, disk_overallocate: 0, upload_size: 100, daemon_listen: 8080, daemon_sftp: 2022 });
  }
  const id = node.attributes.id;
  await daemon.admin(`application/nodes/${id}/allocations`, 'POST', { ip: address, ports: [`${m[1]}-${m[2]}`] });
  if (local) return res.json({ message: `Ports added to this server's node. Done.` });

  const config = JSON.stringify(await daemon.admin(`application/nodes/${id}/configuration`));
  res.json({ message: 'Run this as root on the new Ubuntu VPS:', command: `set -e
apt-get update && apt-get install -y curl certbot
command -v docker || curl -fsSL https://get.docker.com | sh
certbot certonly --standalone -d ${fqdn} --agree-tos --register-unsafely-without-email -n
mkdir -p /etc/pterodactyl
cat > /etc/pterodactyl/config.yml <<'CFG'
${config}
CFG
chmod 600 /etc/pterodactyl/config.yml
curl -fsSL -o /usr/local/bin/wings https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_$(dpkg --print-architecture)
chmod +x /usr/local/bin/wings
printf '[Unit]\\nAfter=docker.service\\nRequires=docker.service\\n[Service]\\nWorkingDirectory=/etc/pterodactyl\\nExecStart=/usr/local/bin/wings\\nRestart=on-failure\\n[Install]\\nWantedBy=multi-user.target\\n' > /etc/systemd/system/wings.service
systemctl daemon-reload && systemctl enable --now wings` });
});
