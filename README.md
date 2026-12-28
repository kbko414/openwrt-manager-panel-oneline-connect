# KBKO OpenWrt Setup — one line

OpenWrt router ကို KBKO panel (https://router.kxant.net) နဲ့ ချိတ်ဖို့
SSH ဝင်ပြီး တစ်ကြောင်းတည်း ရိုက်ရုံပါပဲ ဆရာ။

## သုံးနည်း

Router ထဲ SSH ဝင်ပါ —

```
ssh root@192.168.2.1
```

ပြီးရင် ဒီတစ်ကြောင်း ရိုက်ပါ —

```
wget -qO- https://raw.githubusercontent.com/kbko414/openwrt-manager-panel-oneline-connect/main/install.sh | sh
```

`DONE` ပြလာရင် ပြီးပါပြီ။ Panel ဖွင့်ပါ — https://router.kxant.net

## ဘာတွေ လုပ်ပေးလဲ

1. Panel ရဲ့ SSH public key ကို router ထဲ ထည့်ပေးတယ်
   (public key ပဲမို့ GitHub မှာ တင်ထားလည်း လုံခြုံပါတယ်)
2. Firewall rule `kbko-panel-ssh` ထည့်ပေးတယ် —
   VPN tunnel ဘက်က panel server တစ်ခုတည်းကပဲ router SSH ဝင်လို့ရမယ်။
   Internet က တခြားသူ ဝင်လို့ မရပါ။
3. ပြီးရင် key + rule ရှိမရှိ ပြန်စစ်ပြီး VPN tunnel တက်မတက် ပြောပြတယ်။

## သိထားရန်

- ထပ်ခါထပ်ခါ run လည်း ရပါတယ် — key/rule အဟောင်းကို အစားထိုးတာမို့
  နှစ်ထပ် မဖြစ်ပါ။
- Run တိုင်း firewall config ကို `/etc/config/firewall.kbko-bak-<date>`
  အဖြစ် backup အရင် သိမ်းပါတယ်။
- ဒီ script က firmware မတင်ပါ၊ WiFi / LAN / WAN / VPN config ကို
  မထိပါ။ AmneziaWG interface နဲ့ `vpn` firewall zone ရှိပြီးမှ
  run ရပါမယ် — မရှိရင် error ပြပြီး ဘာမှ မပြောင်းပါ။
- `[warn] VPN tunnel ... NOT reachable` ပြရင် tunnel ကျနေတာပါ။
  Router မှာ `ifup awg` ရိုက်ပြီး ပြန်စမ်းပါ။
