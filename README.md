# qBachTorRick

A trackerless BitTorrent-style Peer-to-Peer file sharing system.

## Prerequisites

- Python 3.12+ (tested with Python 3.12)

## Quickstart

`main.py` will init a single BitTorrent node. A config file is required. Sample `config.json`:

```json
{
  "advertise_ip": "public.reachable.ip.address",
  "port": 6881,
  "peer_port": 9000,
  "torrents_dir": "/path/to/torrents",
  "data_dir": "/path/to/data",
  "bootstrap": ["public.reachable.ip.address", 6881]
}
```

`bootstrap` is not required for the very first node. `torrents_dir` and `data_dir` by default points to `./torrents` and `./data` respectively.

To run:

```sh
python3 main.py config.json
```

## Deployment

A Terraform/OpenTofu plan is provided in `infra/` to quickly spin up a DHT network.

First, define variables in `infra/terraform.tfvars`:

```
aws_region          = "us-west-1"
instance_type       = "t3.micro"
ssh_key_name        = "qbachtorrick"
ssh_public_key_path = "~/.ssh/qbachtorrick.pub"
dht_port            = 6881
peer_port           = 9000
peer_cidrs          = ["0.0.0.0/0"]
```

Replace `ssh_public_key_path` with the local path to your SSH public key (or create a new keypair). SSH is allowed only from the public IP of the machine that runs `tofu apply`; it is detected automatically, and running `tofu apply` again updates it if your IP changes. `peer_cidrs` controls which IP addresses may connect to the DHT and peer ports.

Once completed, apply the plan:

```sh
cd infra/
tofu init
tofu validate
tofu plan
tofu apply
```

To view public IPs to connect to the network, use `tofu output public_ips`.

Once completed, these instances will not automatically run the program. You'll need to do this manually.

To remove these resources:

```sh
tofu destroy
```

### Demo Scripts

All demo scripts are found in the `tests/` directory. 

`step-0-demo.sh` builds the AWS infrastructure for testing the project by deploying 4x EC2 instances with proper routing for communication. It then clones the repo onto the instance.

`../infra/start-nodes.sh`writes the config files onto each EC2 instance with its public IP and uses node 1 as its bootstrap node. Afterwards, starts the nodes in a TMUX session called "qbt" so that we can later attach to it.

`step-1-demo.sh` attachs to the 4 window panes in read-only mode so that we can see live updates as commands are piped into them.

`step-2-demo.sh` sets up the macOS node by getting the public IP and asking for the TCP port (default is 9000) and the UDP port (default is 6881). It writes the config file and returns the command to run in the termnal to start the node. 

`step-3-demo.sh` is the real demostration of the project, which creates the 4 files of varying sizes locally, gives instructions to add the torrents and announce them via the qBachTorRick instance. Afterwards, copies over the .torrent files to each of the EC2 instances and then downloads them. There is live progress of the download as well.
`step-verify-sha256.sh` verifies on all nodes that the particular file shares the same SHA-256 checksum across all nodes. 

`step-4-demo.sh` tears down the entire infrastructure built on AWS. 

## Contributors

Ricardo (35%):

- Implemented the torrent file and client interface.
- Implemented EC2 instances deployment and setup scripts.
- Tested the implementations and performed the demo.

Bach (65%):

- Implemented the DHT and swarm communication + maintenance.
- Implemented file transfer.
