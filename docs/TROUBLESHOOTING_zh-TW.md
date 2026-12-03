# 疑難排解

English: [TROUBLESHOOTING.md](TROUBLESHOOTING.md)

本外掛的每一則訊息都以 `[dellpowerstore:<storeid>]` 為前綴，所以請從這裡開始查：

```bash
journalctl -t pvestatd -t pvedaemon | grep dellpowerstore
```

---

## 出現 `Parameter verification failed (400)` 或 `No such storage`

該節點沒有安裝套件。叢集內**每一台**節點都要安裝；`/etc/pve/storage.cfg` 是全叢集共用的，但外掛程式碼不是。

```bash
# 在出錯的那台節點上
dpkg -l jt-pve-storage-dellemc
```

升級之後，也請在每台節點執行 `systemctl restart pvestatd`：reload 無法可靠地替換已經載入記憶體的 Perl 模組。

---

## 儲存顯示 `inactive`

`inactive` 表示健康檢查輪詢失敗，它**不會**影響執行中的 VM：那些 VM 的裝置仍然對應著，I/O 也不受影響。

```bash
journalctl -t pvestatd -n 50 | grep dellpowerstore
```

依值得檢查的順序，常見成因如下：

1. **帳號密碼。** journal 中會看到 `HTTP 401`。請確認 `dell-username` 與 `dell-password`，以及該帳號在 PowerStore Manager 中沒有被鎖定。
2. **管理網路。** 出現的是逾時而不是 401。請從「該台節點」確認連線是否可達。
3. **儲存伺服器回應慢。** 健康路徑只給 `dell-status-timeout` 秒（預設 5 秒）且只嘗試一次。負載很重的儲存伺服器可能讓儲存在某一次輪詢變成 `inactive`，下一次就恢復；若持續發生再調高逾時。
4. **沒有可用路徑。** iSCSI 情況下，若沒有任何 portal 可達，`activate_storage` 會直接失敗，訊息中會列出它嘗試過哪些。

如果**其他**儲存也在同一時間變成 `inactive`，請懷疑是這個儲存太慢：PVE 是依序輪詢儲存的，一個慢的會拖累其他。`dell-status-timeout` 存在的目的就是限制這件事。

---

## 過一段時間之後，新磁碟就掃不到了

症狀是：儲存伺服器上有建立 volume、對應也存在，但主機端始終沒有出現裝置；舊的 volume 仍然正常。

PowerStore 對 UI 與 REST／PSTCLI **各自維護一組自動 LUN ID 序列**。REST 那一組從 200 開始，而且只會往上加，ID 不會重用。PVE 叢集會不斷地掛載與卸載，於是那個計數器一路往上爬，直到超過主機 SCSI 層會掃描的範圍，之後的每一顆新磁碟都看不到。

本外掛就是為此改為自行配發 LUN ID，從 `pstore-lun-id-base`（預設 1）往上找空號填補，因此不應該再發生。要確認某台 host 目前的狀況：

```
在 PowerStore Manager 中開啟 Compute > Host Information > <host> > Mapped Volumes，
檢視 LUN 欄位
```

若發現有本外掛啟用之前留下的高 ID，請把那些 volume 卸載後重新掛載，讓它們取得較低的 ID。

Dell 自己的知識庫文章（[KB 000199943](https://www.dell.com/support/kbdoc/en-us/000199943/)）替這道天花板標出了實際數字：ESXi 預設掃描 LUN ID 0～1023，而 **Linux 搭配 Emulex FC 驅動只掃描 0～255**。這正是本外掛止於 255、而不是止於儲存伺服器所允許上限的原因 —— 主機不會掃描的 LUN ID，對 PVE 而言就等於那個 volume 不存在，而且任何一端都不會回報錯誤。

同一篇文章也給了「ID 已經爬高、又不想重新掛載」時的解法：建立一個 OS 類型為 **Windows** 的 host 物件，PowerStore 會把它限制在 LUN ID 0～254，於是又會開始重複使用低位 ID。

---

## `Cannot delete volume ... device is still in use`

外掛會拒絕刪除「已掛載、有 holder、或被行程開啟」的 volume，訊息中會列出它找到什麼。

最常見的成因**不是**執行中的 VM，而是主機端的 LVM 自動啟用了位於客體磁碟**內部**的 volume group；這在從舊版 PVE 升級上來的節點上很常見：

```bash
lsblk /dev/mapper/<wwid>
vgs -o vg_name,vg_uuid,pv_name
```

停用該客體 VG 之後再重試：

```bash
vgchange -an <guest_vg_name>
```

要避免再次發生，請在 `/etc/lvm/lvm.conf` 的 `devices` 區段加入過濾規則：

```
global_filter = [ "r|/dev/mapper/36.*|", "r|/dev/dm-.*|", "a|.*|" ]
```

全新安裝的 PVE 9 已經有過濾規則，升級上來的節點通常沒有。

---

## 所有路徑都失效的殘留 multipath 裝置

從其他節點刪掉的 volume，會在本節點留下一個指向已不存在儲存的 map。外掛的 orphan 清理機制會自動移除，但必須同時滿足：該 WWID 已追蹤超過寬限期（10 分鐘）**且**連續三次輪詢都沒在儲存伺服器上出現，而且裝置處於閒置狀態。這些防護存在的理由是：清掉一個實際仍在使用的裝置，等於毀掉一台執行中 VM 的磁碟。

外掛不認得的裝置只會被回報，不會被移除：

```
orphan cleanup: /dev/mapper/36... is not on this storage's array and is not
tracked by any Dell storage on this node
```

要手動移除，一次處理一個 map：

```bash
multipathd disablequeueing map <wwid>
dmsetup message <wwid> 0 fail_if_no_path
multipath -f /dev/mapper/<wwid>
# 只有在上一步失敗時才用：
dmsetup remove --force --retry <wwid>
```

**絕對不要用 `multipath -F`**（大寫 F）。它會清掉節點上所有未使用的 map，包含不屬於本外掛管理的儲存。

---

### 手動移除儲存之後殘留的 sd 路徑

把 map flush 掉並不是全部。一顆 LUN 每條路徑都會在本節點形成一個 `/dev/sd*`，而在儲存伺服器不再提供它之後，這些裝置仍會留在 kernel 裡 —— 沒有任何機制會自動移除 sd 裝置。它們平時是安靜的，直到 multipathd 被 reload：此時它會試著為每一個殘留裝置建立 map，journal 就會出現：

```
device-mapper: table: multipath: error getting device (-EBUSY)
multipathd: dm_addmap: libdm task=0 error: Device or resource busy
```

判斷特徵是：某個 WWID 已經沒有 `/dev/mapper` 項目、`dmsetup ls` 也查不到，但 `/dev/disk/by-id/scsi-*` 底下還在。外掛只會清理自己刪掉的 volume；在儲存伺服器端手動移除的 LUN、或整台儲存下架，都不在這個範圍內。請在**每一台節點**上逐條移除：

```bash
# 先確認沒有任何東西在使用它。
grep -rl '<wwid>' /etc/pve/qemu-server/ /etc/pve/lxc/ 2>/dev/null   # 預期沒有輸出
mount | grep '<wwid>'                                              # 預期沒有輸出

while ls /dev/disk/by-id/scsi-<wwid> >/dev/null 2>&1; do
    dev=$(readlink -f /dev/disk/by-id/scsi-<wwid>)
    echo 1 > /sys/block/$(basename $dev)/device/delete
    sleep 0.5
done
```

每移除一條，by-id 連結就會指向下一條路徑，因此迴圈要跑到全部清完為止。

---

## 行程卡在 D state、節點無回應

不可中斷睡眠無法被任何訊號清除，包括 SIGKILL。一旦 PVE 服務進入這個狀態，該節點只能重開機。

成因幾乎都是「對沒有可用路徑的裝置持續排隊 I/O」，也就是這些裝置套用到了 `no_path_retry queue` 或 `queue_if_no_path`：

```bash
grep -rE 'no_path_retry|queue_if_no_path|dev_loss_tmo' \
    /etc/multipath.conf /etc/multipath/conf.d/
multipath -ll     # 找出所有路徑都失效的 map
```

把設定改成 `no_path_retry 30`、`fast_io_fail_tmo 5`、`dev_loss_tmo 60`，然後：

```bash
systemctl restart multipathd     # 是 restart，不是 reload
```

`reload` 只會重讀檔案，`restart` 才會重新套用 device-mapper 狀態。

---

## 某個 volume 的裝置始終沒有出現

錯誤訊息本身已經帶上失敗當下的主機端狀態：multipathd 的視角、該 WWID 是否已有 map、udev 是否建立了節點，以及 iSCSI session 的狀態。請先讀那段訊息，再考慮重現問題。

有一種情況特別值得注意：`rescan` 只會對核心回報為 `LOGGED_IN` 的 session 發出。停在 `FAILED` 或 `REOPEN` 的 session 會被跳過，因此只能經由那條路徑到達的 volume，等再久也不可能被探索到。符合這個情況時，診斷訊息會明講。

```bash
iscsiadm -m session
cat /sys/class/iscsi_session/session*/state
```

FC 環境：

```bash
cat /sys/class/fc_host/host*/port_state
cat /sys/class/fc_remote_ports/rport-*/port_state
```

---

## 復原 VM 設定

儲存快照還原的是磁碟。VM 的設定放在 `/etc/pve`，不在快照範圍內，因此每次快照都會另外把設定寫進磁碟旁邊的一個 1 MB volume。

```bash
# 看看有哪些可用
pve-dell-config-get -l ps1 100

# 還原其中一個
pve-dell-config-get ps1 100 before-upgrade > /etc/pve/qemu-server/100.conf
```

當 `/etc/pve` 本身已經不存在，或 pvedaemon 起不來時，這個工具可以直接跟儲存伺服器溝通：

```bash
pve-dell-config-get -r --portal 10.0.0.5 --username pveadmin \
    --password secret ps1 100 before-upgrade
```

過程中該 volume 會以唯讀方式掛載，結束後自動卸載並解除對應，即使失敗或按下 Ctrl-C 也一樣。

---

## 完整複製（Full Clone）很慢

這是預期行為，也無法從外掛這端解決。PVE 對完整複製的實作是 `alloc_image` 加上 `qemu-img` 逐區塊複製，完全不會呼叫外掛的 `clone_image`。想要儲存伺服器端的即時精簡複製，請使用**連結複製（Linked Clone）**。

---

## 刪除範本失敗

範本的標記快照是所有由它衍生的連結複製的來源。只要那些複製還存在，儲存伺服器就會拒絕刪除，外掛會把相依物件列出來。請先刪掉那些複製。

---

## 加入 PowerStore 時出現 `the format of the port name ... is incorrect`

0.7.96 已修正：FC 的 WWPN 以無冒號的形式送出，而 PowerStore 要的是
`21:00:f4:c7:aa:a0:a2:50`。儲存伺服器在「port name」的位置回填的是 host 名稱，所以那則訊息
指向了錯的東西。請升級。

## `this node's initiators already belong to another host object`

PowerStore 規定一個 initiator 只能屬於一個 host 物件，而儲存伺服器上通常早就有一個屬於這台
節點的 —— 多半是當初做 fabric 分區時建立的。自 0.7.98 起，外掛會直接使用那個物件而
不是另建一個，所以看到這則訊息，代表遇到了它不會替您決定的兩種情況之一：

- **那個 host 同時持有別台的埠。** 對應到它的磁碟區會被那些東西看見。請給這台節點一個
  自己的 host 物件；若您本來就想讓整個叢集共用一個，請設 `dell-host-mode shared`。
- **這台節點的埠散在兩個 host 物件上。** 請在 PowerStore Manager 裡合併；一個節點就是
  一個 host 物件。

要看某台節點最後認到哪個物件：

```bash
cat /var/lib/pve-storage-dellemc/<storeid>-host
```

沒有這個檔案，代表外掛建立並使用自己的 `pve-<叢集>-<節點>`。刪掉這個檔案，下一次啟用
就會重新解析一次。

## PowerVault ME：管理連線在儲存伺服器上累積

`show sessions` 看到數量一直往上，而 ME 沒有任何指令可以清掉它們 —— 只能等儲存伺服器
逾時，預設 1800 秒。

本外掛開出去的每一個連線都會歸還：長命行程在 TTL 汰換時歸還，短命行程做完工作時歸還。
在 0.8.14 之前會破壞這件事的，是「快取在一個以 `POSIX::_exit` 結束的行程裡」的
client —— 那種結束方式完全不會跑任何清理。自 0.8.14 起，只有載入本外掛的那個行程會快取
client；任何經由 `fork` 到達的行程，都是每次呼叫建一個，呼叫返回時就把連線還回去。

如果連線仍然累積，最有用的量測是「輪詢有沒有 fork」。在節點上，趁 `pvestatd` 正在輪詢時：

```bash
watch -n1 'ps -eo pid,ppid,etimes,cmd | grep [p]vestatd'
```

如果每隔幾秒就看到多一行 `pvestatd`、又消失，代表輪詢跑在一個分叉出來的子行程裡。請把
那個畫面連同版本（`dpkg-query -W jt-pve-storage-dellemc`）與 `pveversion` 一起提供。

無論如何都有效的緩解方式，是建立一個連線逾時很短的專用帳號 —— 見
`docs/CONFIGURATION_zh-TW.md`。

## PVE 9.3：SAN 頁面把這個外掛的磁碟區列為未使用

Proxmox VE 9.3 新增了兩個能毀掉 LUN 的 SAN 頁面：

- **資料中心 → SAN**，其中的**新增共用 LVM**（Add Shared LVM）精靈會抹除選定的 LUN，
  再在上面建立 Volume Group。
- **節點 → 磁碟 → SAN**，列出節點看得到的所有 SAN LUN，並可以**抹除**（Wipe）其中一個，
  或在上面**建立 Volume Group**。

不要對這個外掛的磁碟區做這些事，每一項都會毀掉儲存伺服器上的客體磁碟。兩個頁面判斷
「使用中」的方式相同，說明如下。

這個檢視判斷 LUN 是否使用中，依據的是 PVE 自己的儲存：LVM Volume Group、iSCSI target、
NVMe over Fabrics subsystem、LVM base 磁碟區。它沒有辦法詢問第三方外掛，所以這個外掛的磁碟區
只有在**同一個節點**上有行程以寫入模式開啟它時才算使用中。為了讓客體可以遷移，磁碟區會一直
對應到每個節點，所以除了客體正在執行的那個節點以外，其他節點連執行中客體的磁碟都會列為
`unused`。停機中客體的磁碟、範本，以及備份時讀取用的複製，則在每個節點都是 `unused`。PVE
允許抹除這些磁碟區，LUN 上有分割區也擋不住，抹除時會先清掉分割區。這是用 PVE 9.3 自己的
LUN 掃描，對另一家廠商的第三方外掛實測的結果，它的 LUN 連接方式和這裡相同。

在這兩個頁面動任何 LUN 之前，先到儲存伺服器上查。這個外掛建立的磁碟區帶有該儲存的名稱前置字串
（除非 `dell-name-prefix` 另有設定，否則是 `pve-<storeid>-`）。在有這個外掛儲存的節點上，
廠商是 Dell 的 LUN，在儲存伺服器確認之前都應該當作是它的磁碟區。

資料中心 → SAN 也負責管理 PVE 自己 SAN 儲存的 multipath。這部分和本外掛可以共存：PVE
只會把 WWID 加進 `/etc/multipath/wwids`，從不刪除本外掛認領的 WWID，它的 drop-in 也是
`/etc/multipath/conf.d/` 底下它自己的檔案。以上是讀 PVE 9.3.1 原始碼得到的。

不過那裡有一項設定會蓋過本外掛：針對單一 WWID 的 multipath 項目可以設定 **No Path Retry**，
而且接受 `queue` 這個值。單一 WWID 的項目優先於本外掛的 `devices` 區段，所以那顆 LUN
在所有路徑都斷掉時，會回到無限期排隊 I/O，上面的客體會卡住而不是收到錯誤。不要為本外掛的
LUN 新增項目。本外掛自己的拆除流程不受影響：移除 map 之前，它會在執行期間對那個 map
關閉排隊，不管設定檔怎麼寫。

## 回報問題時要收集的資訊

```bash
pveversion -v | head -5
dpkg -l jt-pve-storage-dellemc
journalctl -t pvestatd -t pvedaemon --since '30 min ago' | grep -i dell
multipath -ll
iscsiadm -m session          # 或上面的 FC 指令
cat /etc/pve/storage.cfg     # 請先把密碼移除
```
