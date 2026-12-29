# KBKO OpenWrt Setup — one line, အကုန်လုံး

OpenWrt router တစ်ခုလုံး setup ကို SSH ဝင်ပြီး တစ်ကြောင်းတည်းနဲ့
ပြီးအောင် လုပ်ပေးတဲ့ script ပါ ဆရာ။ ထပ်ခါထပ်ခါ run လည်း ရပါတယ်
(အဟောင်းကို အစားထိုးတာမို့ နှစ်ထပ် မဖြစ်ပါ)။

## သုံးနည်း

Router ထဲ SSH ဝင်ပါ —

```
ssh root@192.168.2.1
```

ပြီးရင် ဒီတစ်ကြောင်း ရိုက်ပါ —

```
wget -qO- https://raw.githubusercontent.com/kbko414/openwrt-manager-panel-oneline-connect/main/install.sh | sh
```

Script က မေးတာတွေ ဖြေပေးပါ ဆရာ —

1. WiFi နာမည် (default `win room`) + password
   (password အလွတ်ထားရင် အဟောင်းပဲ ဆက်သုံးမယ်)
2. Gaming WiFi နာမည် (default `win gaming`) + password + band (2g/5g/both)
3. SQM ဖွင့်မလား (default မဖွင့်ပါ)
4. AmneziaWG `.conf` file စာသားကို paste လုပ်ပြီး **Ctrl-D** နှိပ်ပါ။
   VPN အဟောင်း ဆက်သုံးချင်ရင် ဘာမှ paste မလုပ်ဘဲ Ctrl-D ပဲ နှိပ်ပါ။

`DONE` ပြလာရင် ပြီးပါပြီ။ Panel — https://router.kxant.net

## ဘာတွေ လုပ်ပေးလဲ

- Hostname + Myanmar timezone
- LAN `192.168.2.1/24`၊ WAN DHCP (ZTE က dial ပြီးသား၊ PPPoE မလို)
- AmneziaWG package မရှိရင် တင်ပေးတယ် (25.12.5 ath79/generic သာ)
- VPN interface `awg` — paste လုပ်တဲ့ conf ကနေ ဆောက်တယ်၊
  **keepalive 25** (tunnel မတစ်အောင်) + MTU 1280
- Firewall zone `vpn` + lan→vpn forwarding + flow offloading
- WiFi `win room` = VPN ထွက်တယ်
- WiFi `win gaming` = VPN မပါ၊ Myanmar line တိုက်ရိုက်
  (gaming + banking app အတွက်၊ `192.168.3.1/24` policy routing)
- Panel ချိတ်ဖို့ SSH key + firewall rule `kbko-panel-ssh`
  (panel server တစ်ခုတည်းကပဲ ဝင်လို့ရမယ်)
- **awg watchdog** — ၂ မိနစ်တစ်ခါ စစ်တယ်၊ handshake ၁၈၀ စက္ကန့်ထက်
  ကြာနေရင် endpoint ပြန် resolve လုပ်ပြီး tunnel အလိုအလျောက် restart
  လုပ်ပေးတယ် (လက်နဲ့ Restart နှိပ်စရာ မလိုတော့ပါ)
- SQM ရွေးရင် 13.5/13.5 Mbps (flow offloading ပိတ်သွားမယ်)
- Run တိုင်း config backup ကို `/etc/kbko-backup-<date>` မှာ သိမ်းတယ်

## လုံခြုံရေး

VPN private key နဲ့ WiFi password တွေကို run တဲ့အချိန်မှာပဲ
ရိုက်ထည့်/paste လုပ်ရတာပါ။ Script ထဲမှာရော GitHub ပေါ်မှာရော
လျှို့ဝှက်ချက် တစ်ခုမှ မပါပါ။

## သိထားရန်

- မီးပျက်ပြီး router ပြန်တက်ရင် အကုန် အလိုအလျောက် ပြန်တက်ပါတယ်။
  Cmd ပြန်ရိုက်စရာ မလိုပါ။
- LAN IP ပြောင်းသွားရင် SSH ပြတ်သွားပါမယ်။
  `ssh root@192.168.2.1` နဲ့ ပြန်ဝင်ပါ။
- `WARN: VPN tunnel not reachable` ပြရင် `awg show` နဲ့
  `logread | grep -i awg` စစ်ပါ။
