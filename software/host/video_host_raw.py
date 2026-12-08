"""udpraw is part of video_host.py now (--transport udpraw, --raw-dev/--raw-src-mac/...); this name is kept so
the commands of the Ethernet handover v2 (video_host_raw.py ...) keep working."""
from video_host import main

if __name__ == "__main__":
    main()
