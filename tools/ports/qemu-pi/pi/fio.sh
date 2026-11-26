# run in guest: sh fio.sh DEV
D=$1
f() { n=$1; shift; doas fio --name=$n --filename=$D --direct=1 --ioengine=libaio --runtime=15 --time_based --group_reporting --output-format=terse --terse-version=3 "$@" 2>/dev/null | awk -F';' -v n=$n '{printf "%-10s read %7.1f MB/s %7d iops lat %6.0f us | write %7.1f MB/s %7d iops lat %6.0f us\n", n, $7/1024, $8, $40, $48/1024, $49, $81}'; }
f seqwrite --rw=write --bs=1M --iodepth=16 --size=4G
f seqread  --rw=read  --bs=1M --iodepth=16 --size=4G
f randr4k  --rw=randread  --bs=4k --iodepth=32 --numjobs=2 --size=4G
f randw4k  --rw=randwrite --bs=4k --iodepth=32 --numjobs=2 --size=4G
f randr4kq1 --rw=randread --bs=4k --iodepth=1 --size=4G
f fsync8k  --rw=randwrite --bs=8k --iodepth=1 --fsync=1 --size=4G
f mixed    --rw=randrw --rwmixread=70 --bs=8k --iodepth=16 --numjobs=2 --size=4G
