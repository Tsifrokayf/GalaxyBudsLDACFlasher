# Galaxy Buds Custom Flasher (macOS · Windows · Android)

Кроссплатформенный нативный прошивальщик для Samsung Galaxy Buds на базе неподписанных чипов BES (`SM-R510`, `SM-R420`, `SM-R530`, `SM-R540`, `SM-R630`, `SM-R640`) с автоматическим бэкапом оригинального стока, откатом в 1 клик, выбором кодеков (**LDAC**, **aptX HD**, **aptX Classic**), аппаратным усилением громкости **DAC** (`0..+9.0 дБ`, безопасный потолок `+6.0 дБ`), экспортом полной диагностики наушников и встроенной проверкой обновлений.

- **Автор:** [Tsifrokayf](https://github.com/Tsifrokayf)
- **Репозиторий:** [github.com/Tsifrokayf/GalaxyBudsLDACFlasher](https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher)
- **Поддержать разработку (CloudTips):** [pay.cloudtips.ru/p/d783fec6](https://pay.cloudtips.ru/p/d783fec6)
- **Отправить диагностику / баг-репорт:** [GitHub Issues](https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher/issues)

Протокол Bluetooth RFCOMM (SPP), CRC16-CCITT и конечный автомат Samsung FOTA (`FOTA_OPEN`, `FOTA_CONTROL`, `FOTA_DOWNLOAD_DATA`, `FOTA_UPDATE`, `FOTA_RESULT`) портированы с открытой кодовой базы [timschneeb/GalaxyBudsClient](https://github.com/timschneeb/GalaxyBudsClient).

---

## Готовые сборки (Releases)

Скачать готовые файлы можно на странице [Releases](https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher/releases/latest):

| Платформа | Файл | Стек | Патчинг кодеков и громкости DAC |
|---|---|---|---|
| **macOS** | `GalaxyBudsFlasher-macOS-1.1.0.zip` | Swift + `IOBluetooth` + `WKWebView` | Живая компиляция Thumb-2 (`ARMv8-M Mainline / Cortex-M33`) под любой сток |
| **Windows (x64)** | `GalaxyBudsFlasher-Windows-x64.exe` | Нативный Rust + Win32 `AF_BTH` RFCOMM + `WinHTTP` (1 файл, без установки) | Встроенный офлайн-пакет `buds_patches.bdsp` (6 моделей x 8 наборов кодеков + любой сдвиг DAC) |
| **Android** | `GalaxyBudsFlasher-1.1.0.apk` | Нативный Java + `BluetoothSocket` RFCOMM + `WebView` (без Root, ~1.0 МБ) | Встроенный офлайн-пакет `buds_patches.bdsp` (6 моделей x 8 наборов кодеков + любой сдвиг DAC) |

---

## Совместимость и предупреждение о рисках

> **Проверенные модели (`SM-R510`):** прошивать можно, но автор не несёт ответственности за возможные сбои в процессе прошивки не по его вине (разрыв Bluetooth, закрытый кейс, разряд аккумулятора наушников).
>
> **Непроверенные модели (`SM-R420`, `SM-R530`, `SM-R540`, `SM-R630`, `SM-R640`):** на физических наушниках **не тестировались** (риск 50/50). Прежде чем брать на себя риск, рекомендуется подключить наушники, открыть вкладку **«Журнал» -> «Экспорт диагностики»** и прикрепить полученный `.json` файл в [GitHub Issues](https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher/issues), чтобы автор проверил точную версию ПО и телеметрию именно ваших наушников.

| Модель | Код | SoC (BTH ядро) | Сток макс. DAC | Подпись | Статус проверки |
|---|---|---|---:|---|---|
| Galaxy Buds2 Pro | `SM-R510` | BES1600 (`Cortex-M33`) | `-2.0 дБ` | Нет | **Проверено на железе (можно шить)** |
| Galaxy Buds3 FE | `SM-R420` | BES1603 (`Cortex-M33`) | `-8.0 дБ` | Нет | **Не тестировалось на железе (риск 50/50, скиньте логи на GitHub)** |
| Galaxy Buds3 | `SM-R530` | BES1603 (`Cortex-M33`) | `-7.0 дБ` | Нет | **Не тестировалось на железе (риск 50/50, скиньте логи на GitHub)** |
| Galaxy Buds4 | `SM-R540` | BES1603 (`Cortex-M33`) | `-6.0 дБ` | Нет | **Не тестировалось на железе (риск 50/50, `-Os`, 15.2 КБ свободно)** |
| Galaxy Buds3 Pro | `SM-R630` | BES1700 (`Cortex-M33`) | `-5.0 дБ` | Нет | **Не тестировалось на железе (риск 50/50, скиньте логи на GitHub)** |
| Galaxy Buds4 Pro | `SM-R640` | BES1702 (`Cortex-M55`) | `-5.0 дБ` | Нет | **Не тестировалось на железе (риск 50/50, скиньте логи на GitHub)** |
| Buds / Buds+ / Live / Pro / Buds2 / FE / Core / On | `R170..U600` | Broadcom / BES2500 / Подписанные | `-` | Блок | **Автоматически отклоняется** |

---

## Возможности

- **Строгая совместимость с Cortex-M33 (`ARMv8-M Mainline`):** весь патч собирается под `-target thumbv8m.main-none-eabi -mcpu=cortex-m33 -mfpu=fpv5-sp-d16` и проходит обязательный пост-дизассемблерный верификатор (0 инструкций ARMv8.1-M `LE`/`WLS`/`DLS`/`CSEL`/MVE, 0 `blx`, 0 `.data`/`.bss`), что гарантирует совместимость как с `Cortex-M33` (`BES1600/1603/1700`), так и с `Cortex-M55` (`BES1702`).
- **Экспорт диагностики наушников:** кнопка **«Экспорт диагностики»** во вкладке **«Журнал»** опрашивает подключённые наушники по SPP, собирает сырые HEX-ответы (`DEBUG_SKU`, `DEBUG_GET_VERSION`, `DEBUG_GET_ALL_DATA`, `DEBUG_BUILD_INFO`, `DEBUG_SERIAL_NUMBER`, `VERSION_INFO`, `EXTENDED_STATUS`, `FOTA_*`), метаданные трейлера BES (`CHIP`, `CHIP_SUBSYS`, `KERNEL`, `boot_struct`, CRC32, SHA-256) и полный журнал, после чего сохраняет `.json` (на Android сразу открывает системное меню «Поделиться», на macOS/Windows выделяет файл в Finder/Explorer и копирует в буфер).
- **Умный фильтр Bluetooth:** в списке отображаются только сопряжённые поддерживаемые Samsung Galaxy Buds.
- **Автоматический бэкап стока:** скачивает оригинальный стоковый `.bin` из `galaxy-buds-firmware-archive`, проверяет `0xCAFECAFE` + CRC32 + SHA-256 и хранит локально для отката в 1 клик.
- **Выбор кодеков без удаления стока:** **LDAC** (до 96 кГц / 24 бит), **aptX HD** (48 кГц / 24 бит), **aptX Classic** (Android / macOS / Windows). Штатные SBC, AAC, SSC и LC3 сохраняются.
- **Аппаратное усиление громкости DAC:** сдвигает калибровочные таблицы громкости в `.rodata` на `+0.5..+9.0 дБ` с жёстким безопасным потолком `+6.0 дБ` и сохранением нулевой ступени тишины `[0]`.
- **Защитные блокировки FOTA:** сверка модели, отказ при `boot_struct.flag != 0` (Secure Boot), проверка связи обоих наушников (L+R) и заряда (`>= 15%`), `WakeLock` на Android во время передачи.

---

## Пересборка из исходников

```bash
# 0. Обновить офлайн-пакет патчей buds_patches.bdsp (48 вариантов x 6 моделей, Cortex-M33 verified)
python3 patcher/gen_patch_bundle.py

# 1. macOS (.app)
./build.sh

# 2. Android (.apk)
./android/build_android.sh

# 3. Windows (standalone .exe, кросс-компиляция с macOS)
./windows/build_windows.sh
```
