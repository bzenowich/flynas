 #!/bin/sh
 nohup socat -u FILE:/dev/ttyUSB0,b115200,raw,echo=0 OPEN:console.log,creat,append >/dev/null 2>&1 &
 nohup socat -u UNIX-LISTEN:serial-in.sock,fork,unlink-early FILE:/dev/ttyUSB0,raw,echo=0 >/dev/null 2>&1 &
