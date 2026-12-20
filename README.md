<p align="center">
  <img src="src/Switcher.iconset/icon_128x128@2x.png" width="98" height="98" alt="">
</p>

<h1 align="center">ChatGPT Switcher</h1>

<p align="center">
  <strong>Аккаунты ChatGPT и лимиты Codex в одном окне macOS.</strong><br>
  Сравните остатки, выберите профиль и начните вход одним нажатием.
</p>

<p align="center">
  <strong><a href="https://github.com/Xitrilis/ChatGPT-Switcher/releases/download/v0.3.8/ChatGPT-Switcher-0.3.8.zip">Скачать для macOS</a></strong>
  &nbsp; · &nbsp; <a href="docs/guide.md">Настройка</a>
  &nbsp; · &nbsp; <a href="https://github.com/Xitrilis/ChatGPT-Switcher/releases/tag/v0.3.8">Версия 0.3.8</a>
  &nbsp; · &nbsp; <a href="docs/en.md">English</a>
</p>



https://github.com/user-attachments/assets/2ef65a43-47d3-4ee8-b8d9-8598418122aa



<p align="center">
  <a href="https://github.com/Xitrilis/ChatGPT-Switcher/releases/download/v0.3.8/ChatGPT-Switcher-v4-1080p.mp4">«Один клик» · Скачать ролик в Full HD</a> &nbsp; · &nbsp; 36 секунд &nbsp; · &nbsp; 60 кадров/с
</p>

## Первый запуск

Понадобятся **macOS 14+**, **Python 3.10+**, инструменты командной строки Apple и приложение ChatGPT с комплектным Codex CLI. [Проверить совместимость](docs/guide.md#установка-и-обновление)

1. Распакуйте [архив 0.3.8](https://github.com/Xitrilis/ChatGPT-Switcher/releases/download/v0.3.8/ChatGPT-Switcher-0.3.8.zip) и откройте `Install.command`. Установщик соберёт приложение на вашем Mac и загрузит зависимости.
2. Откройте пустую строку или нажмите <kbd>⌘</kbd> <kbd>N</kbd>. Укажите почту, сохраните профиль и выберите браузер под его названием.
3. В меню **…** выберите **Подключить лимиты**. Для входа нажмите на имя или номер профиля.

> Сохраните работу перед переключением. После подтверждённой смены аккаунта Switcher даёт 10 секунд на отмену перезапуска ChatGPT. Автоперезапуск можно отключить в настройках.

## Как выбрать профиль

![ChatGPT Switcher показывает доступные лимиты и время сброса для четырёх демонстрационных профилей](docs/overview.jpg)

**Сравните лимиты.** В примере у «Личного» закончился пятичасовой лимит, а у «Студии» осталось 93% на пять часов и 98% на неделю. Данные обновляются каждые пять минут или по <kbd>⌘</kbd> <kbd>R</kbd>. Мониторинг доступен для №2–5. Аккаунт №1 исключён.

**Выберите браузер один раз.** В режиме Codex Switcher запоминает выбор для каждого профиля. Доступны Safari, обычный Яндекс, отдельный профиль Яндекса, Chrome и Chrome Test. [Чем отличаются режимы](docs/guide.md#первый-профиль)

**Проверьте вход.** Switcher сверяет почту сохранённой сессии Codex с выбранным профилем. Дополнительные проверки сайта и выбор рабочего пространства могут потребовать вашего участия.

## Данные и разрешения

Пароли и необязательные ключи TOTP хранятся в Связке ключей macOS. Для автозаполнения в Safari и обычном Яндексе нужен «Универсальный доступ». Сохранение обоих факторов на одном Mac подходит только для доверенного устройства. [Подробнее о данных и разрешениях](SECURITY.md)

<details>
<summary><strong>Сборка из исходников и проверка</strong></summary>

В корне проекта на Mac выполните

```sh
make check
```

Команда запускает автономные тесты Python и Swift и проверяет сборочные файлы. Для установки после проверки выполните `bash Install.command`.

[Интерфейс SwiftUI](src/Switcher.swift) · [Обработчик входа](src/browser.py) · [Тесты](tests) · [Установщик](Install.command)

</details>

---

Независимый проект для macOS. Не связан с OpenAI. [Помощь](docs/guide.md#если-что-то-не-работает) · [О ролике](docs/guide.md#о-ролике)
