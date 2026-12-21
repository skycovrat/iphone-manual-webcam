# Tethercam с ручными настройками

Основа — Tethercam v0.1.19, лицензия GPL-3.0 (см. LICENSE).
Добавлена кнопка с ползунками слева вверху экрана iPhone.
В ней доступны ручные ISO и выдержка, коррекция EV в автоматическом режиме,
ручная температура и оттенок баланса белого. Настройки применяются к активному
объективу в пределах возможностей устройства и выбранной частоты кадров.
Управление реализовано на iPhone. Протокол и Windows-приложение не изменены.

## Сборка IPA

На Mac с Xcode и Homebrew установите XcodeGen (brew install xcodegen).
Из корня проекта выполните:

    cd ios
    xcodegen
    xcodebuild -project Tethercam.xcodeproj -scheme Tethercam -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build

Затем упакуйте приложение:

    mkdir -p Payload
    cp -R build/Build/Products/Release-iphoneos/Tethercam.app Payload/
    codesign --force --sign - --timestamp=none Payload/Tethercam.app
    zip -qry Tethercam-manual.ipa Payload

Также добавлен workflow Manual camera IPA для запуска в собственном репозитории
GitHub через Actions. Он использует исходный ios.yml и публикует IPA как артефакт
сборки. Для этого нужны права на репозиторий и включённые Actions.

IPA требует подписи для установки через выбранный способ sideload.
Используйте обычный Windows MSI Tethercam v0.1.19.
Изменения не проверены сборкой Xcode или на физическом iPhone.
