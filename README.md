# hy2server

**S o c i o C y b e r n e e r i n g   I n c .**

Сервер Hysteria2 и API ключей для [hy2tui](https://github.com/sociocyber1/hy2tui) и CyberVPN.
Ставится одной командой на Debian 11/12 и заменяет 3x-ui.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/sociocyber1/hy2server/main/install.sh)
```

Запускать от root на чистом VPS. Установщик спросит домен, получит для него сертификат
Let's Encrypt (SNI = домен), поднимет Hysteria2 и API ключей, затем проверит себя.

[English below](#english)

---

## Что спросит установщик

| Вопрос | По умолчанию |
|---|---|
| Домен сервера (A-запись → IP VPS) | — (обязательно) |
| Дополнительный домен для API, например `api.sociocyber.site` | тот же домен |
| Email для Let's Encrypt | без email |
| API-ключ для hy2tui | новый случайный; можно вставить старый ключ, тогда готовые сборки hy2tui работают без настройки |
| Маскировка salamander | да, как в старых ключах |
| Прыжки портов в ключах | нет |
| Новый порт SSH | не менять |
| fail2ban | да |
| Остановить 3x-ui, если найден | да (данные останутся в `/etc/x-ui`) |

Всё спрашивается в начале. Дальше установка идёт сама, с анимацией шагов, загрузки и проверки.

## Что получится

```
клиент (hy2tui / v2rayNG)
   │  UDP 443  или любой порт 20000–30000 (nftables → 443)
   ▼
Hysteria2 ── auth: http ──► hy2api (127.0.0.1:8787) ── clients.json
   │  TCP 80/443 и HTTP/3: обычный сайт-прикрытие
   │  /api/…  → hy2api (тот же сертификат)
   ▼
интернет (TCP и UDP: Discord, звонки, игры)
```

- **Hysteria2** — официальное ядро с GitHub, SHA-256 проверяется по `hashes.txt`.
- **Сертификат Let's Encrypt** для домена. Продление идёт через `certbot.timer` (webroot) без
  перезапуска VPN: Hysteria перечитывает сертификат при каждом подключении.
  Если получить сертификат не удалось, сервер работает на самоподписанном (`insecure=1` +
  `pinSHA256` в ключах). Позже выполни `hy2ctl cert`.
- **Ключи без перезапуска.** Hysteria спрашивает пароль у hy2api, поэтому создание и
  пересоздание ключа никого не отключает. При пересоздании старая сессия этого ключа
  сразу закрывается.
- **Новый ключ — новый порт.** Каждый ключ получает случайный порт из 20000–30000, и все эти
  порты ведут на 443. Если провайдер душит порт, `R` в hy2tui выдаёт ключ на другом порту.
- **Discord voice и звонки.** UDP включён, UDP-сессии живут 120 с. Если у сервера нет IPv6,
  выход идёт только по IPv4, чтобы приложения не зависали на IPv6. Буферы UDP увеличены
  до 16 МБ, для TCP включён BBR.
- **Чтобы провайдер не видел.** С salamander в трафике нет признаков QUIC/TLS/SNI.
  Без salamander это обычный HTTP/3 к вашему домену с настоящим сертификатом. На TCP 80/443
  и на попытки «прощупать» сервер отвечает обычный сайт (`/var/lib/hy2api/www`, можно
  заменить своим). Полной невидимости это не гарантирует.
- **Безопасность.** Клиенты не достают из туннеля до 127.0.0.1 и частных сетей, SMTP (25)
  закрыт. API-ключ клиентов умеет только создавать и пересоздавать ключи, с лимитом
  30 запросов в час на IP. Список, удаление и остальное — только с admin-ключом из `hy2ctl`.

## hy2tui

После установки `hy2ctl hy2tui` покажет, что вписать в `~/.config/hy2tui/config.toml`
(раздел `[settings]`), и готовую команду:

```bash
sed -i -e 's|^api_url = .*|api_url = "https://ВАШ.ДОМЕН"|' \
       -e 's|^api_key = .*|api_key = "API-КЛЮЧ"|' ~/.config/hy2tui/config.toml && hy2tui key
```

Дальше всё автоматически: первый запуск создаёт ключ этого компьютера, `R` или
`hy2tui key` пересоздаёт его.

**Чтобы уже установленные hy2tui заработали без настройки:**
1. При установке укажи доп. домен `api.sociocyber.site` и направь его A-запись на новый VPS.
2. Вставь старый API-ключ из hy2tui, когда установщик спросит.

## API (совместимо с hy2tui)

| Запрос | Ключ | Тело | Ответ |
|---|---|---|---|
| `POST /api/create-client` | `X-API-Key` | `{"email": "<id>", "days": 0}` | `{"success": true, "hysteria2_url": "hysteria2://…", "password", "port", "hysteria2_url_hop"}`; если id уже есть — `{"success": false, "msg": "client exists"}` |
| `POST /api/recreate-client` | `X-API-Key` | `{"email": "<id>"}` | новый пароль и порт, старая сессия закрыта; если id нет — создаётся |
| `GET /api/clients` | admin | — | список: онлайн, трафик, когда заходил |
| `POST /api/get-client`, `/api/delete-client`, `/api/set-client` | admin | `{"email": …}` | ключ / удаление / `{"enabled": false, "days": 30}` |
| `GET /api/status`, `GET /api/health` | admin / любой | — | состояние |

`days: 0` — бессрочно. Клиенты API, которые не подключались 90 дней, удаляются сами;
hy2tui в этом случае просто получит новый ключ.

## hy2ctl

```
hy2ctl list                 все ключи: онлайн, трафик, когда заходили
hy2ctl add  ИМЯ [ДНЕЙ]      новый ключ (телефон, друг…) + QR-код
hy2ctl show ИМЯ             показать ключ и QR-код
hy2ctl renew ИМЯ            пересоздать (новый пароль и порт)
hy2ctl del  ИМЯ             удалить
hy2ctl off|on ИМЯ           выключить / включить
hy2ctl hy2tui               что вписать в hy2tui
hy2ctl apikey [new]         показать / сменить API-ключ
hy2ctl hop on|off           прыжки портов в новых ключах
hy2ctl status               службы, сертификат, клиенты
hy2ctl test                 самопроверка: TCP, UDP (DNS + STUN, как голос Discord), пересоздание ключа
hy2ctl logs [api]           журнал Hysteria (или API)
hy2ctl cert                 заново получить сертификат Let's Encrypt
hy2ctl ssh-port ПОРТ        сменить порт SSH (с проверкой sshd -t)
hy2ctl fail2ban on|off      защита SSH от перебора
hy2ctl update               обновить ядро Hysteria и hy2server, ключи сохраняются
hy2ctl uninstall [--purge]  удалить
```

## Порты

Если у провайдера VPS есть свой файрвол в панели, открой там:
`UDP 443`, `UDP 20000–30000`, `TCP 80`, `TCP 443` и порт SSH.
ufw, если он включён, установщик настроит сам.

## Без вопросов (для скриптов)

```bash
HY2_DOMAIN=vpn.example.com HY2_YES=1 bash install.sh
# ещё: HY2_API_DOMAIN HY2_EMAIL HY2_API_KEY HY2_OBFS=1|0 HY2_HOP=0|1 HY2_SSH_PORT=2222
#      HY2_FAIL2BAN=1|0 HY2_STOP_XUI=1|0 HY2_SELF_SIGNED=1 HY2_PORT=443 HY2_HOP_RANGE=20000-30000
```

## Файлы

| Путь | Что |
|---|---|
| `/etc/hy2api/config.json` | настройки и ключи API (root:hy2, 0640) |
| `/etc/hy2api/hysteria.yaml` | конфиг Hysteria (создаётся из config.json) |
| `/etc/hy2api/tls/` | сертификат |
| `/var/lib/hy2api/clients.json` | ключи клиентов |
| `/var/lib/hy2api/www/` | сайт-прикрытие |
| `/usr/local/lib/hy2api/` | hy2api.py, install.sh, ядро Hysteria |
| службы | `hy2-server`, `hy2api`, `hy2-porthop` |

---

Поддержать автора и развитие: [boosty.to/scelab](https://boosty.to/scelab) ·
[sociocyber.site](https://sociocyber.site) · sociocyber1@gmail.com

---

<a name="english"></a>
## English

Hysteria2 server plus a key API for hy2tui / CyberVPN. One command on Debian 11/12 replaces 3x-ui:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/sociocyber1/hy2server/main/install.sh)
```

The installer asks for the domain, gets a Let's Encrypt certificate (SNI = domain) and installs the
official Hysteria2 core (SHA-256 checked). It also sets up `hy2api` for Hysteria's HTTP auth and as the
key API, a decoy web site on TCP 80/443, UDP port hopping 20000–30000 → 443, UDP/BBR tuning, and
optionally a new SSH port and fail2ban. At the end it runs a self-test: TCP and UDP (DNS and STUN, like
Discord voice) through the tunnel, plus a key re-create that rejects the old key.

The API is hy2tui-compatible: `POST /api/create-client` and `POST /api/recreate-client` with `X-API-Key`,
answering `{"success": true, "hysteria2_url": …}`. Admin calls (`/api/clients`, `get-client`,
`delete-client`, `set-client`, `status`) need the separate admin key. `hy2ctl` uses it for you.

License: GPL-3.0 · SocioCyberneering Inc.
