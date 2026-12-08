"""udpraw is part of yolo_host.py now (--port udpraw:IP:PORT, --raw-dev/--raw-src-mac/...); this name is kept so
the commands of the Ethernet handover v2 (yolo_host_raw.py ...) keep working."""
from yolo_host import main

if __name__ == "__main__":
    main()
