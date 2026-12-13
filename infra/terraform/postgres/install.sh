#!/bin/bash
# Terraform задаёт параметры узла в начале user_data.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y postgresql-common mdadm python3-boto3 python3-yaml curl cron
echo 'create_main_cluster = false' >> /etc/postgresql-common/createcluster.conf
apt-get install -y postgresql-16 patroni etcd-server python3-etcd pgbackrest
systemctl stop patroni etcd || true

# На новой ВМ выбираем пустые диски без разделов и сигнатур файловых систем.
mapfile -t disks < <(lsblk -dnpo NAME,TYPE | awk '$2=="disk"{print $1}' |
  while read -r dev; do
    if [[ $(lsblk -nr "$dev" | wc -l) == 1 ]] && ! blkid "$dev" >/dev/null; then
      echo "$dev"
    fi
  done)
[[ ${#disks[@]} == "$DISKS" ]] || exit 1
device=${disks[0]}
if (( DISKS > 1 )); then
  mdadm --create /dev/md0 --level=0 --raid-devices="$DISKS" "${disks[@]}"
  mdadm --detail --scan >> /etc/mdadm/mdadm.conf
  device=/dev/md0
fi
mkfs.ext4 -m 0 "$device"
mkdir -p /srv/postgres
echo "UUID=$(blkid -s UUID -o value "$device") /srv/postgres ext4 defaults 0 2" >> /etc/fstab
mount /srv/postgres
install -d -o postgres -g postgres -m 700 /srv/postgres/data /etc/patroni
cat >/etc/default/etcd <<EOF
ETCD_NAME=$ZONE
ETCD_DATA_DIR=/var/lib/etcd/exchange
ETCD_INITIAL_CLUSTER_TOKEN=$SCOPE
ETCD_INITIAL_CLUSTER=$MEMBERS
ETCD_LISTEN_PEER_URLS=http://$NODE_IP:2380
ETCD_INITIAL_ADVERTISE_PEER_URLS=http://$NODE_IP:2380
ETCD_LISTEN_CLIENT_URLS=http://127.0.0.1:2379
ETCD_ADVERTISE_CLIENT_URLS=http://127.0.0.1:2379
EOF
systemctl enable --now etcd
umask 077
export REGION SCOPE ZONE NODE_IP MEMBERS REMOTE DB
python3 - <<'PY'
import os, pwd
from pathlib import Path
import boto3
import yaml

env = os.environ
ip = env['NODE_IP']
scope = env['SCOPE']
region = env['REGION']
name = scope.replace('ap-southeast-1-finance', 'ap-northeast-1-finance')
params = boto3.client('ssm', region_name=region)
def credential(role):
    result = params.get_parameter(Name='/'+name+'/'+role, WithDecryption=True)
    return dict(username=role, password=result['Parameter']['Value'])

# У каждого узла свои сертификаты сервера и реплики. Их выдаёт общий для кластера центр сертификации.
directory = Path('/etc/patroni')
account = pwd.getpwnam('postgres')
for filename in ('ca.crt', 'server.crt', 'server.key', 'replica.crt', 'replica.key'):
    key = f"/{scope}/{env['ZONE']}/{filename}"
    path = directory/filename
    path.write_text(params.get_parameter(Name=key, WithDecryption=True)['Parameter']['Value'])
    path.chmod(0o600)
    os.chown(path, account.pw_uid, account.pw_gid)

replica = credential('replicator')
replica.update(sslmode='verify-ca', sslrootcert=str(directory/'ca.crt'),
               sslcert=str(directory/'replica.crt'), sslkey=str(directory/'replica.key'))
settings = dict(ssl='on', ssl_cert_file=str(directory/'server.crt'), ssl_key_file=str(directory/'server.key'),
                ssl_ca_file=str(directory/'ca.crt'), wal_level='logical', max_replication_slots=32, max_wal_senders=32,
                max_slot_wal_keep_size='64GB', password_encryption='scram-sha-256')
if env['DB'] in ('finance','identity'):
    settings.update(archive_mode='on', archive_timeout='60s',
                    archive_command='pgbackrest --stanza='+scope+' archive-push %p')
dcs = dict(ttl=15, loop_wait=3, retry_timeout=5,
           postgresql=dict(use_slots=True, parameters=settings))
if ',' in env['MEMBERS']:
    dcs.update(synchronous_mode=True, synchronous_mode_strict=True, synchronous_node_count=1)
if env['REMOTE']:
    dcs['standby_cluster'] = dict(host=env['REMOTE'], port=5432, create_replica_methods=['basebackup'])
    dcs.pop('synchronous_mode', None)
    dcs.pop('synchronous_mode_strict', None)
pg = dict(listen='127.0.0.1,'+ip+':5432', connect_address=ip+':5432', data_dir='/srv/postgres/data',
          bin_dir='/usr/lib/postgresql/16/bin',
          authentication=dict(superuser=credential('postgres'),replication=replica),
          pg_hba=['local all postgres peer','host all all 127.0.0.1/32 scram-sha-256','hostssl replication replicator 10.0.0.0/8 scram-sha-256 clientcert=verify-ca',
                  'hostssl all all 10.0.0.0/8 scram-sha-256'])
config = dict(scope=scope, name=env['ZONE'], etcd3=dict(host='127.0.0.1:2379'),
              restapi=dict(listen=ip+':8008',connect_address=ip+':8008'),
              bootstrap=dict(dcs=dcs, initdb=['data-checksums',{'encoding':'UTF8'}]),postgresql=pg)
Path('/etc/patroni/config.yml').write_text(yaml.safe_dump(config))
PY
chown postgres:postgres /etc/patroni/config.yml
if [[ $DB == finance || $DB == identity ]]; then
  cat >/etc/pgbackrest.conf <<EOF
[global]
repo1-type=s3
repo1-s3-bucket=$BUCKET
repo1-s3-region=$REGION
repo1-s3-endpoint=s3.$REGION.amazonaws.com
repo1-s3-key-type=auto
repo1-path=/pg/$SCOPE
repo1-retention-full=36
process-max=8
repo1-storage-upload-chunk-size=100MiB
[$SCOPE]
pg1-path=/srv/postgres/data
EOF
  chown postgres:postgres /etc/pgbackrest.conf
  cat >/etc/cron.d/exchange-backup <<EOF
*/5 * * * * postgres /usr/bin/curl -fsS http://$NODE_IP:8008/primary >/dev/null && /usr/bin/pgbackrest --stanza=$SCOPE stanza-create
0 1 * * * postgres /usr/bin/curl -fsS http://$NODE_IP:8008/primary >/dev/null && /usr/bin/pgbackrest --stanza=$SCOPE --type=full backup
EOF
  chmod 644 /etc/cron.d/exchange-backup
fi
systemctl enable --now patroni
