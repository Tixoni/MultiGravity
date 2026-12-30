# 🪐 MultiGravity
<p align="center">
  <img src="https://img.shields.io/badge/Windows-10%20%7C%2011-0078D6?style=for-the-badge&logo=windows&logoColor=white" alt="Windows 10 | 11">
  <img src="https://img.shields.io/badge/PowerShell-5.1-5391FE?style=for-the-badge&logo=powershell&logoColor=white" alt="PowerShell 5.1">
  <img src="https://img.shields.io/badge/python-3670A0?style=for-the-badge&logo=python&logoColor=ffdd54" alt="Python">
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=for-the-badge" alt="MIT License"></a>
  <a href="https://github.com/Tixoni/MultiGravity/stargazers"><img src="https://img.shields.io/github/stars/Tixoni/MultiGravity?style=for-the-badge" alt="GitHub stars"></a>
  <a href="https://github.com/Tixoni/MultiGravity/issues"><img src="https://img.shields.io/github/issues/Tixoni/MultiGravity?style=for-the-badge" alt="GitHub issues"></a>
</p>

Лёгкий лаунчер для Windows, который позволяет запускать несколько аккаунтов **Google Antigravity (Gemini)** и **Codex Desktop (GPT)** одновременно. Каждый аккаунт работает в своём изолированном профиле со своим входом, историей и настройками, а в одном окне видны почта, тариф, цветные ярлыки, лимиты моделей и общая статистика использования.

<p align="center">
  <img src="docs/screenshot-main.png" width="415" alt="Список аккаунтов Gemini">
  <img src="docs/screenshot-codex.png" width="415" alt="Окружения Codex Desktop">
</p>
<p align="center">
  <img src="docs/screenshot-stats.png" width="415" alt="Общая статистика Gemini и Codex">
  <img src="docs/screenshot-settings.png" width="415" alt="Настройки аккаунта и цветные ярлыки">
</p>

<details>
  <summary>Настройки хаба (сервисы, акцентные темы, обновления)</summary>
  <p align="center">
    <img src="docs/screenshot-hub-settings.png" width="415" alt="Настройки хаба — отслеживаемые сервисы, темы и обновления">
  </p>
</details>

## 🌟 Возможности
- **Несколько сервисов в одном хабе** — поддержка **Antigravity (Gemini)** и **Codex Desktop (GPT)** с панелью переключения под шапкой (`Ctrl+1` / `Ctrl+2`) и выбором отслеживаемых сервисов в настройках хаба.
- **Несколько аккаунтов одновременно** — основной аккаунт и любое число изолированных профилей, каждый в отдельном окне; для Codex можно создать новый профиль или подключить готовый `CODEX_HOME` без повторного входа.
- **Управление в один клик** — запуск, переключение на окно уже запущенного аккаунта, закрытие, кнопка «Закрыть все сессии» и анимированное обновление статусов и лимитов.
- **Персонализация карточек** — перетаскивание аккаунтов мышкой, выбор цвета иконки, **цветные перетаскиваемые ярлыки** и настройка видимых полос лимитов для каждого аккаунта.
- **Лимиты моделей** — 5-часовые и недельные лимиты для Google (Gemini), не-Google (Claude, GPT) и Codex (GPT) с временем до сброса.
- **Подробная и общая статистика** — сводка по одному аккаунту или сразу по всем сервисам с фильтром **Gemini / Codex (GPT)**, карточкой оценки стоимости по API (`Cost Estimation`), тепловой картой активности с переключателем метрик и сохраняемым рекордом дня, режимами **Список / Свечи** по аккаунтам и моделям и периодами «Сегодня / 7 дней / 30 дней / Всё время».
- **Создание профилей** с чистыми настройками, с настройками основного аккаунта или копией другого профиля. Вход и токены при этом никогда не копируются.
- **Автообновление по GitHub Releases** — фоновая проверка новых релизов, просмотр списка изменений прямо в хабе и установка в один клик (через `git` или ZIP-архив) с автоперезапуском; автопроверку можно отключить в настройках хаба.
- **Обслуживание** — подписи профилей, отдельный браузер профиля, логи, папки данных, удаление и починка профилей.
- **Ничего лишнего** — только PowerShell и WPF, которые уже есть в Windows, и Python для подсчёта статистики и консольной утилиты профилей.

## ⚙️ Требования
- **Windows** 10 или 11.
- **Antigravity** — десктопное приложение: [antigravity.google/download](https://antigravity.google/download) (если используется сервис Gemini).
- **Codex Desktop** — опционально, из Microsoft Store или как `.exe` (если используется сервис Codex).
- **Python 3** — [python.org/downloads](https://www.python.org/downloads/). При установке отметьте «Add python.exe to PATH».
- **VPN** — Antigravity и модели Google доступны не во всех регионах (в том числе недоступны в России). VPN должен быть включён и при входе в аккаунт, и во время работы.
- **[Open AG Patcher](https://github.com/trustybird/AvenCores-open-antigravity-patcher)** — патчер, который снимает региональную проверку аккаунта в Antigravity.

## 🚀 Установка
1. **Включите VPN.**
2. **Установите Antigravity** с [antigravity.google/download](https://antigravity.google/download), запустите его и войдите в свой основной Google-аккаунт.
3. **Пропатчите Antigravity** с помощью [Open AG Patcher](https://github.com/trustybird/AvenCores-open-antigravity-patcher): закройте Antigravity, запустите патчер от имени администратора и выберите пункт `2` *Antigravity 2.0 patch*.
   Все профили MultiGravity используют одну установку Antigravity, поэтому патч применяется один раз. **После обновления Antigravity патч нужно применить заново.**
4. **Установите Python 3**, если его ещё нет.
5. **Скачайте MultiGravity** и положите в постоянную папку (ярлык будет ссылаться на неё):
   ```bash
   git clone https://github.com/Tixoni/MultiGravity.git
   ```
   или **Code → Download ZIP** и распакуйте архив.
6. **Запустите `install.cmd`.** Он проверит Python и Antigravity, соберёт иконку MultiGravity из значка установленного Antigravity и создаст ярлык **MultiGravity** на рабочем столе и в меню «Пуск».

## 🧭 Как пользоваться
1. Откройте MultiGravity ярлыком.
2. Нажмите **«Новый аккаунт»**, введите имя профиля латиницей и подпись (например, почту), нажмите **«Создать»**. Откроется отдельное окно Antigravity — войдите в нём во второй Google-аккаунт.
3. Дальше запускайте любой аккаунт кнопкой **«Запустить»**. У запущенного аккаунта кнопка **«Открыть»** переключает на его окно.

| Элемент | Что делает |
|---|---|
| **Панель сервисов** (`Ctrl+1` / `Ctrl+2`) | Переключает вкладки между **Gemini** (Antigravity) и **Codex** (GPT) |
| **Запустить / Открыть** | Запускает аккаунт или переключает на его окно. То же — двойной клик по карточке |
| **Перетаскивание карточки** | Меняет порядок аккаунтов в списке |
| **⋯ → Статистика** | Подробная статистика использования выбранного аккаунта |
| **⋯ → Настройки…** | Цвет иконки, перетаскиваемые цветные ярлыки и выбор отображаемых полос лимитов |
| **⋯ → Закрыть** | Закрывает окна аккаунта, как крестиком: приложение успеет спросить про несохранённые файлы |
| **⋯ → Подпись…** | Подпись профиля в списке |
| **⋯ → Логи / Папка** | Открывает папку логов или данных аккаунта |
| **⋯ → Удалить… / Отключить…** | Удаляет профиль (или отключает внешнее окружение Codex без удаления файлов) |
| **Новый аккаунт / Подключить** (`Ctrl+N`) | Создаёт новый профиль Antigravity или подключает/создаёт окружение Codex |
| График внизу | Общая статистика по всем отслеживаемым аккаунтам и сервисам |
| Кнопка питания внизу | Закрыть все сессии активного сервиса |
| Гаечный ключ внизу | Проверить и починить профили Antigravity (`pgrav doctor --fix`) |
| Папка внизу | Открыть папку профилей активного сервиса |
| Шестерёнка внизу | Настройки хаба: отслеживаемые сервисы, путь к Codex Desktop и проверка обновлений |
| Стрелка внизу | Обновить статусы и лимиты с индикацией прогресса |

## 🖥️ Консольный режим (pgrav)
Профили создаются и запускаются консольной утилитой [ParaGravity](https://github.com/edison-land/paragravity) (`pgrav`), она уже лежит в `vendor/paragravity`. Ей можно пользоваться и без лаунчера — из корня репозитория:

```bat
vendor\paragravity\pgrav.cmd list
```

| Действие | Команда |
|---|---|
| Профили и их статус | `pgrav list` |
| Запустить профиль | `pgrav launch work` |
| Остановить профиль | `pgrav stop work --force` |
| Новый аккаунт | `pgrav create work --links minimal --launch` |
| С настройками основного аккаунта | `pgrav create work --links minimal -i` |
| Копия профиля | `pgrav create new --clone-from old --links minimal` |
| Удалить профиль | `pgrav delete work` |
| Починить профили | `pgrav doctor --fix` |
| Лог запуска | `pgrav logs work` |

Чтобы писать просто `pgrav`, добавьте папку `vendor\paragravity` в переменную `PATH`.

## 📊 Откуда берутся данные
- **Почта и тариф (Antigravity)** — из локального файла входа профиля (`email` из `id_token`, токены никуда не передаются) и локального API language server запущенного Antigravity (`GetUserStatus` на `127.0.0.1`).
- **Почта, тариф и лимиты (Codex)** — из локального `auth.json` внутри `CODEX_HOME`, локального `codex.exe app-server` (`account/rateLimits/read`) и офлайн-фолбэка из последних локальных `.jsonl`-сессий.
- **Статистика** — `stats.py` читает локальные базы разговоров Antigravity (`.gemini\antigravity\conversations\*.db`) и локальные сессии Codex (`sessions\*.jsonl` / `*.jsonl.zst`, `state_5.sqlite`) только на чтение и берёт метаданные генераций: модель, токены, длительность. Тексты разговоров не сохраняются и никуда не отправляются.
- **Кеш** настроек хаба, ярлыков, цветов, лимитов, рекордов и статистики — в `%LOCALAPPDATA%\MultiGravity\` (`cache.json`, `antigravity-stats-cache.json`, `codex-stats-cache.json`, `records.json`).

## ⚠️ Частые проблемы
- **Запрос висит на «Working» или модель не отвечает** — проверьте, что VPN включён и Antigravity пропатчен (после обновления — заново). Попробуйте другую модель: остаток лимитов виден в карточке аккаунта.
- **Не видно лимитов и тарифа** — их отдаёт только запущенный аккаунт. Запустите его и подождите около 10 секунд.
- **Вместо названия модели техническое имя** — названия подтягиваются, когда аккаунт запущен, и дальше запоминаются.
- **Лаунчер не открывается** — запустите `install.cmd` и проверьте, что Python найден. Чтобы увидеть ошибку, запустите из папки проекта:
  ```bat
  powershell -ExecutionPolicy Bypass -File launcher.ps1
  ```
- **Окна разных аккаунтов выглядят одинаково** — переключайтесь кнопкой «Открыть» в лаунчере: она поднимает окно нужного аккаунта.

## 🔒 Безопасность
- Токены входа профилей хранятся локально в `%USERPROFILE%\.antigravity-profiles`, `%USERPROFILE%\.codex` и `%USERPROFILE%\.codex-profiles`. Не синхронизируйте эти папки с облаком и не добавляйте их в Git.
- Профили Antigravity создаются с `--links minimal`: в профиль не пробрасываются `~/.ssh`, `~/.config` и другие скрытые папки.
- Лаунчер не отправляет ваши данные на сторонние серверы: все метаданные и статистика читаются локально (а для лимитов используются только локальные интерфейсы установленных приложений Antigravity и Codex). Единственный сетевой запрос самого лаунчера — опциональная проверка новых релизов на `api.github.com`, которую можно отключить в настройках хаба.

## 🗂️ Структура проекта
- `launcher.ps1` — окно лаунчера (PowerShell + WPF).
- `launcher.vbs` — запуск лаунчера без окна консоли.
- `stats.py` — подсчёт статистики по локальной истории разговоров.
- `install.cmd`, `install.ps1` — проверка зависимостей и создание ярлыков.
- `vendor/paragravity/` — консольная утилита ParaGravity (`pgrav`) для работы с профилями.
- `docs/` — скриншоты.

# 📜 Лицензия и атрибуция

Проект распространяется под лицензией MIT. Полный текст лицензии — в файле [`LICENSE`](LICENSE).

В `vendor/paragravity` включена утилита [ParaGravity](https://github.com/edison-land/paragravity) (© ParaGravity Contributors, лицензия MIT) без изменений; её лицензия — в [`vendor/paragravity/LICENSE`](vendor/paragravity/LICENSE).

[Open AG Patcher](https://github.com/trustybird/AvenCores-open-antigravity-patcher) — отдельный проект под лицензией GPL-3.0, в этот репозиторий он не входит.

Antigravity — продукт Google. MultiGravity — неофициальный проект и не связан с Google.
