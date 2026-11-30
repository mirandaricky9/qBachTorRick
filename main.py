import asyncio
import dataclasses
import json
import logging
import os
import pathlib
import shlex
import signal
import sys

from src import utils
from src.bittorrent import BitTorrentNode
from src.config import DHTConfig, PeerConfig
from src.models import peer
from src.torrent import metainfo

LOGGER = logging.getLogger(__name__)

# Errors a command can raise for bad input or network trouble.
# TimeoutError and ConnectionError are both subclasses of OSError.
COMMAND_ERRORS = (ValueError, RuntimeError, OSError, KeyError)


@dataclasses.dataclass
class Session:
    """State shared by every command handler."""

    node: BitTorrentNode
    peer_config: PeerConfig
    advertise_ip: str


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def resolve_swarm_id(session: Session, text: str) -> int:
    """Accept a full 64-hex swarm ID, or a unique prefix (4+ chars) of a loaded torrent's ID.
    """

    text = text.lower()
    if len(text) == 64:
        return utils.hex_to_id(text)
    if len(text) < 4:
        raise ValueError("Use at least 4 characters of the swarm ID")

    matches = [
        torrent.swarm_id
        for torrent in session.node.swarm.get_torrents()
        if utils.id_to_hex(torrent.swarm_id).startswith(text)
    ]
    if len(matches) != 1:
        raise ValueError(
            f"'{text}' matches {len(matches)} loaded torrents; use more characters or the full ID"
        )
    return matches[0]


def find_torrent(session: Session, swarm_id: int) -> metainfo.Torrent | None:
    for torrent in session.node.swarm.get_torrents():
        if torrent.swarm_id == swarm_id:
            return torrent
    return None


def progress_text(session: Session, torrent: metainfo.Torrent) -> str:
    have = session.node.get_local_pieces(torrent.swarm_id).bit_count()
    total = torrent.info.num_pieces
    return f"{have}/{total} pieces ({100 * have / total:.1f}%)"


def torrent_file_path(session: Session, swarm_id: int) -> pathlib.Path:
    """Where SwarmClient saved the .torrent (see store._save_torrent())."""

    torrents_dir = pathlib.Path(session.peer_config.torrents_dir).expanduser().resolve()
    return torrents_dir / f"{utils.id_to_hex(swarm_id)}.torrent"


# ---------------------------------------------------------------------------
# Command handlers: each takes (session, args)
# ---------------------------------------------------------------------------


async def cmd_status(session: Session, args):
    node = session.node
    try:
        dht = node.dht
        print(f"DHT: {utils.id_to_hex(dht.node_id)} at {dht.ip}:{dht.port}")
    except RuntimeError:
        print("DHT: not joined (use JOIN ip port)")
    print(f"Peer: {utils.id_to_hex(node.swarm.peer_id)} at {session.advertise_ip}:{node.swarm.peer_port}")

    torrents = node.swarm.get_torrents()
    if not torrents:
        print("No torrents loaded")
    for torrent in torrents:
        connections = len(node.swarm.get_connections(torrent.swarm_id))
        print(
            f"  {utils.id_to_hex(torrent.swarm_id)[:12]}  {torrent.info.name}  "
            f"{progress_text(session, torrent)}  {connections} connection(s)"
        )


async def cmd_join(session: Session, args):
    address = (args[0], int(args[1]))
    await session.node.join_dht(address)
    print(f"Joined DHT through {address[0]}:{address[1]}")


async def cmd_find_nodes(session: Session, args):
    for info in await session.node.find_nodes(utils.hex_to_id(args[0])):
        print(f"  {info}")


async def cmd_routing(session: Session, args):
    for bucket in session.node.get_routing_info():
        print(f"  {bucket}")


async def cmd_create_torrent(session: Session, args):
    content_path = pathlib.Path(args[0]).expanduser().resolve()
    piece_length = int(args[1]) if len(args) == 2 else None

    torrent = await asyncio.to_thread(
        metainfo.Torrent.from_path, content_path, piece_length=piece_length
    )
    swarm_id = await session.node.register_torrent(torrent, data_path=content_path)
    print(f"Created torrent {utils.id_to_hex(swarm_id)}")
    print(
        f"  {torrent.info.num_pieces} pieces of {torrent.info.piece_length} bytes"
    )
    print(f"  .torrent saved to {torrent_file_path(session, swarm_id)}")
    print("  Copy that file to other nodes, then ANNOUNCE here so they can find you.")

    # On restart, saved torrents are reloaded from data_dir/<name>, not from
    # the original path. Warn so a seeder doesn't silently lose its data.
    data_dir = pathlib.Path(session.peer_config.data_dir).expanduser().resolve()
    if content_path != data_dir / torrent.info.name:
        print(
            f"  Warning: content is not at {data_dir / torrent.info.name}; "
            "after a restart this node will not find it and will stop seeding."
        )


async def cmd_add_torrent(session: Session, args):
    swarm_id = await session.node.add_torrent(pathlib.Path(args[0]).expanduser())
    torrent = find_torrent(session, swarm_id)
    print(f"Added torrent {utils.id_to_hex(swarm_id)}")
    if torrent is not None:
        print(f"  {torrent.info.name}: {progress_text(session, torrent)} already on disk")


async def cmd_list_torrents(session: Session, args):
    torrents = session.node.swarm.get_torrents()
    if not torrents:
        print("No torrents loaded")
    for torrent in torrents:
        print(
            f"  {utils.id_to_hex(torrent.swarm_id)}  {torrent.info.name}  "
            f"{progress_text(session, torrent)}"
        )


async def cmd_announce(session: Session, args):
    swarm_id = resolve_swarm_id(session, args[0])
    result = await session.node.announce(swarm_id)
    print(
        f"Announced to {result.replicas_ack_count}/{result.expected_replicas_count} replicas"
    )
    for info in result.failed_contacts:
        print(f"  failed: {info}")


async def cmd_get_peers(session: Session, args):
    swarm_id = resolve_swarm_id(session, args[0])
    peers = await session.node.get_peers(swarm_id)
    if not peers:
        print("No peers found")
    for info in peers:
        print(f"  {info.ip}:{info.port}")


async def cmd_connect(session: Session, args):
    swarm_id = resolve_swarm_id(session, args[0])
    endpoint = peer.PeerInfo(args[1], int(args[2]))
    await session.node.connect_peer(swarm_id, endpoint)
    print(f"Connected to {endpoint.ip}:{endpoint.port}")


async def cmd_download(session: Session, args):
    """Look up peers, connect to all of them, then announce so others find us too.

    The TransferCoordinator starts requesting pieces as soon as connections exist.
    """

    node = session.node
    swarm_id = resolve_swarm_id(session, args[0])
    if find_torrent(session, swarm_id) is None:
        raise ValueError("Torrent not loaded; run ADD_TORRENT /path/to/file.torrent first")

    peers = await node.get_peers(swarm_id)
    me = (session.advertise_ip, node.swarm.peer_port)
    connected = {
        (conn.peer_endpoint.ip, conn.peer_endpoint.port)
        for conn in node.swarm.get_connections(swarm_id)
    }
    targets = [
        info
        for info in peers
        if (info.ip, info.port) != me and (info.ip, info.port) not in connected
    ]
    print(f"Found {len(peers)} peer(s); connecting to {len(targets)}")

    results = await asyncio.gather(
        *(node.connect_peer(swarm_id, info) for info in targets),
        return_exceptions=True,
    )
    for info, result in zip(targets, results):
        if isinstance(result, BaseException):
            print(f"  {info.ip}:{info.port} failed: {type(result).__name__}: {result}")
        else:
            print(f"  {info.ip}:{info.port} connected")

    result = await node.announce(swarm_id)
    print(
        f"Announced to {result.replicas_ack_count}/{result.expected_replicas_count} replicas. "
        "Use PROGRESS to watch the download."
    )


async def cmd_connections(session: Session, args):
    swarm_id = resolve_swarm_id(session, args[0])
    torrent = find_torrent(session, swarm_id)
    connections = session.node.swarm.get_connections(swarm_id)
    if not connections:
        print("No connections")
    for conn in connections:
        remote = conn.remote_pieces
        has = f"{remote.bit_count()}/{torrent.info.num_pieces} pieces" if remote is not None and torrent else "?"
        print(f"  {conn.peer_endpoint.ip}:{conn.peer_endpoint.port}  peer has {has}")


async def cmd_progress(session: Session, args):
    swarm_id = resolve_swarm_id(session, args[0])
    torrent = find_torrent(session, swarm_id)
    if torrent is None:
        raise ValueError("Torrent not loaded")
    print(f"{torrent.info.name}: {progress_text(session, torrent)}")


async def cmd_recheck(session: Session, args):
    swarm_id = resolve_swarm_id(session, args[0])
    torrent = find_torrent(session, swarm_id)
    if torrent is None:
        raise ValueError("Torrent not loaded")
    have = await session.node.recheck(swarm_id)
    print(f"Rechecked {torrent.info.name}: {have}/{torrent.info.num_pieces} pieces on disk")
    print("  Connections for this torrent were closed. Peers reconnect with DOWNLOAD.")


async def cmd_leave(session: Session, args):
    swarm_id = resolve_swarm_id(session, args[0])
    await session.node.leave(swarm_id)
    print(f"Left swarm {utils.id_to_hex(swarm_id)[:12]}")


async def cmd_help(session: Session, args):
    for _, usage, _ in COMMANDS.values():
        print(f"  {usage}")
    print("  SWARM can be the full 64-char ID or a unique prefix (4+ chars) of a loaded torrent.")


async def cmd_quit(session: Session, args):
    print("Stopping node...")


# name: (handler, usage, allowed argument counts)
COMMANDS = {
    "HELP": (cmd_help, "HELP", (0,)),
    "STATUS": (cmd_status, "STATUS", (0,)),
    "JOIN": (cmd_join, "JOIN ip port", (2,)),
    "FIND_NODES": (cmd_find_nodes, "FIND_NODES node_id_hex", (1,)),
    "ROUTING": (cmd_routing, "ROUTING", (0,)),
    "CREATE_TORRENT": (cmd_create_torrent, "CREATE_TORRENT content_path [piece_length]", (1, 2)),
    "ADD_TORRENT": (cmd_add_torrent, "ADD_TORRENT torrent_file_path", (1,)),
    "LIST_TORRENTS": (cmd_list_torrents, "LIST_TORRENTS", (0,)),
    "ANNOUNCE": (cmd_announce, "ANNOUNCE SWARM", (1,)),
    "GET_PEERS": (cmd_get_peers, "GET_PEERS SWARM", (1,)),
    "CONNECT": (cmd_connect, "CONNECT SWARM ip port", (3,)),
    "DOWNLOAD": (cmd_download, "DOWNLOAD SWARM", (1,)),
    "CONNECTIONS": (cmd_connections, "CONNECTIONS SWARM", (1,)),
    "PROGRESS": (cmd_progress, "PROGRESS SWARM", (1,)),
    "RECHECK": (cmd_recheck, "RECHECK SWARM", (1,)),
    "LEAVE": (cmd_leave, "LEAVE SWARM", (1,)),
    "QUIT": (cmd_quit, "QUIT", (0,)),
}


# ---------------------------------------------------------------------------
# Input loop
# ---------------------------------------------------------------------------


def start_stdin_reader(loop: asyncio.AbstractEventLoop, queue: asyncio.Queue):
    """Feed stdin lines into `queue` from the event loop; put None when stdin closes.

    Returns a function that stops watching stdin.
    """

    fd = sys.stdin.fileno()
    buffer = bytearray()

    def on_readable():
        data = os.read(fd, 4096)
        if not data:  # EOF
            loop.remove_reader(fd)
            if buffer:
                queue.put_nowait(buffer.decode(errors="replace"))
                buffer.clear()
            queue.put_nowait(None)
            return
        buffer.extend(data)
        while b"\n" in buffer:
            line, _, rest = buffer.partition(b"\n")
            buffer[:] = rest
            queue.put_nowait(line.decode(errors="replace"))

    try:
        loop.add_reader(fd, on_readable)
    except (OSError, ValueError):
        # stdin is something the event loop can't watch (e.g. /dev/null or a
        # regular file on Linux). Treat it as no interactive input.
        queue.put_nowait(None)
        return lambda: None
    return lambda: loop.remove_reader(fd)


async def command_loop(session: Session) -> bool:
    """Run commands until QUIT (returns True) or stdin closes (returns False)."""

    queue: asyncio.Queue[str | None] = asyncio.Queue()
    stop_reading = start_stdin_reader(asyncio.get_running_loop(), queue)
    print("Type HELP for available commands.")
    try:
        return await _run_commands(session, queue)
    finally:
        stop_reading()


async def _run_commands(session: Session, queue: asyncio.Queue) -> bool:
    while True:
        print("> ", end="", flush=True)
        line = await queue.get()
        if line is None:
            print()
            return False

        try:
            parts = shlex.split(line)
        except ValueError as error:
            print(f"Error: {error}")
            continue
        if not parts:
            continue

        command = parts[0].upper()
        if command not in COMMANDS:
            print(f"Unknown command: {parts[0]}. Type HELP for available commands.")
            continue

        handler, usage, counts = COMMANDS[command]
        args = parts[1:]
        if len(args) not in counts:
            print(f"Usage: {usage}")
            continue

        try:
            await handler(session, args)
        except COMMAND_ERRORS as error:
            print(f"Error: {type(error).__name__}: {error}")
            continue

        if command == "QUIT":
            return True


async def main(config_path: str):
    with open(config_path, encoding="utf-8") as config_file:
        settings = json.load(config_file)

    # DEBUG logs every datagram, which floods the prompt. Override in config.json if needed.
    logging.basicConfig(
        level=str(settings.get("log_level", "INFO")).upper(),
        format="%(levelname)s:%(name)s: %(message)s",
    )

    bootstrap = None
    if settings.get("bootstrap") is not None:
        bootstrap_ip, bootstrap_port = settings["bootstrap"]
        bootstrap = (bootstrap_ip, bootstrap_port)

    peer_defaults = PeerConfig()
    peer_config = PeerConfig(
        port=settings["peer_port"],
        torrents_dir=settings.get("torrents_dir", peer_defaults.torrents_dir),
        data_dir=settings.get("data_dir", peer_defaults.data_dir),
    )
    node = BitTorrentNode(
        advertise_ip=settings["advertise_ip"],
        bind_ip=settings.get("bind_ip", "0.0.0.0"),
        config=DHTConfig(
            port=settings["port"],
            bootstrap=bootstrap,
        ),
        peer_config=peer_config,
    )
    session = Session(node, peer_config, settings["advertise_ip"])

    # Properly handle SIGTERM.
    stopper = asyncio.Event()
    loop = asyncio.get_running_loop()
    loop.add_signal_handler(signal.SIGTERM, stopper.set)

    cli_task = None
    stop_task = None
    try:
        await node.start()

        try:
            await node.join_dht(bootstrap)
        except COMMAND_ERRORS as error:
            print(
                f"Could not join the DHT through {bootstrap}: "
                f"{type(error).__name__}: {error}. Use JOIN ip port to retry."
            )
        else:
            print(f"DHT ID: {node.dht.node_id}, peer ID: {node.swarm.peer_id}")
            LOGGER.info(
                "DHT running at %s:%d (peer port %d)",
                node.dht.ip,
                node.dht.port,
                settings["peer_port"],
            )
            if bootstrap is not None:
                LOGGER.info("Joined DHT through %s:%d", *bootstrap)

            # SwarmClient.start() reloads saved torrents but never announces them,
            # so a restarted seeder can't be found until we announce here.
            for torrent in node.swarm.get_torrents():
                try:
                    result = await node.announce(torrent.swarm_id)
                    print(
                        f"Re-announced {torrent.info.name}: "
                        f"{result.replicas_ack_count}/{result.expected_replicas_count} replicas"
                    )
                except COMMAND_ERRORS as error:
                    print(f"Could not announce {torrent.info.name}: {error}")

        cli_task = asyncio.create_task(command_loop(session))
        stop_task = asyncio.create_task(stopper.wait())
        done, _ = await asyncio.wait(
            {cli_task, stop_task}, return_when=asyncio.FIRST_COMPLETED
        )
        # stdin closed without QUIT: keep serving (headless seeder) until SIGTERM.
        if cli_task in done and cli_task.result() is False:
            print("No interactive input; node keeps running until SIGTERM.")
            await stop_task
    finally:
        for task in (cli_task, stop_task):
            if task is not None:
                task.cancel()
        await asyncio.gather(
            *(task for task in (cli_task, stop_task) if task is not None),
            return_exceptions=True,
        )
        await node.stop()
        loop.remove_signal_handler(signal.SIGTERM)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} /path/to/config.json")
        sys.exit(1)
    try:
        asyncio.run(main(sys.argv[1]))
    except KeyboardInterrupt:
        pass