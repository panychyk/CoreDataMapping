# CoreDataMapping: архітектура та інваріанти

Мова: [English](ARCHITECTURE.md) · **Українська**

Практичні приклади — у [CORE_GUIDE.md](CORE_GUIDE.uk.md). Пакет містить тільки
універсальні persistence helpers. DTO, `NSManagedObject` subclasses, модель Core Data,
container, networking, feature mappers і repositories визначає застосунок.

## Публічний API

| Компонент | Відповідальність |
|---|---|
| `CoreDataEntityIdentity` | Назва Entity, обов'язковий identity-атрибут, Swift key path |
| `CoreDataStorage` | Batch lookup/upsert, створення Entity, membership і reconciliation owned children у межах одного context |
| `CoreDataImporter` | Послідовні `write`, `writeReporting`, `read` і `transaction` на private context, bounded batches, save/rollback/reset |
| `CoreDataImportStatistics` | Незмінний підсумок одного виклику `writeReporting` |

Пакет не декодує DTO й не обходить граф автоматично. Mapper явно встановлює scalar
fields і relationships; він не викликає `save`, `rollback` або `reset`.

`Tests/CoreDataMappingTests/Resources/TestModel.xcdatamodeld` — одна спільна
тестова схема з 49 Entity: 15 для медичного конгресу, 11 для маркетплейсу,
12 для університету й 11 для бронювання подорожей.
`Support/TestStack.swift` завантажує її в окремий `NSInMemoryStoreType` для
кожного тесту графа. Інтеграційні тести використовують тимчасові файли SQLite.
У `MedicalCongress`, `Marketplace`, `University` і
`TravelBooking` лежать власні `NSManagedObject` класи, невеликі графи,
правила запису та сценарії. Схема й фікстури не входять до library target;
у test target немає мережевого, repository чи domain-шару.
Стратегія тестів і опис зв’язків — у [TESTING.md](TESTING.md).

## Context і concurrency

Застосунок створює `NSPersistentContainer`, завантажує store та передає importer-у
`newBackgroundContext()`. `CoreDataImporter(context:)` вимагає private-queue context,
напряму підключений до store coordinator. Цим context користується тільки importer.
Пакет не шукає модель у `Bundle.main` і не створює persistent store.

`NSManagedObject` залишається на черзі свого context. У mapper closure не передавайте
managed objects назовні чи в інший context; назовні повертайте `Sendable` значення.
DTO для `write` та `writeReporting` і результат `read`/`transaction` також мають бути `Sendable`.
Пов'язані Entity у межах одного mapping call належать тому самому context.

Один виклик `write`, `writeReporting` або `read` виконується в одному enqueued `context.perform` block:
порції конкурентних викликів не перемішуються. У кожній порції порядок такий:
cancellation check → map → cancellation check → save за наявності змін → reset. Помилка або скасування
до save відкочує поточну порцію; раніше збережені порції залишаються. Скасування
кооперативне й не перериває вже запущений SQLite save. Undo вимкнений,
тимчасові Objective-C allocations обмежені autoreleasepool.

Якщо скасувати операцію під час очікування в черзі, імпортер виявить це,
коли надійде її черга. Він пропустить мапінг і поверне `CancellationError`.
Для злиття змін імпортер використовує `NSMergePolicy.mergeByPropertyObjectTrump`.

`read` відхиляє mutation через `CoreDataImportError.mutationDuringRead` і накопичує
лише Swift values. `transaction` — одна атомарна мала операція, а не спосіб
обробити необмежений набір даних. Окремі `write` та `read` не утворюють спільну
транзакцію: між ними може завершитися інший import.

## Статистика імпорту

Щоб отримати підсумок, замініть `write` на `writeReporting` і залиште той самий
мапер. Імпортер повертає значення `CoreDataImportStatistics`. Застосунок сам
вирішує, чи показати підсумок користувачу, зберегти його або записати в лог.

```swift
let report = try await importer.writeReporting(snapshots) { batch, storage in
    try mapper.write(batch, using: storage)
}
print(report.inserted, report.updated, report.deleted, report.duration)
```

Якщо потрібен також прогрес, використайте наступний виклик замість попереднього.
Тут `onProgress` — замикання типу `@Sendable (Double) -> Void`, яке надає застосунок.

```swift
let report = try await importer.writeReporting(
    snapshots,
    batchSize: 2,
    progress: { current in onProgress(current.fractionCompleted) }
) { batch, storage in
    try mapper.write(batch, using: storage)
}
print(report.processed, report.total, report.completedBatches)
```

Для п’яти DTO в порціях по два обробник отримає три повідомлення — 40%, 80%
і 100%. `fractionCompleted` дорівнює частці `processed` від `total`. Кожен DTO
рахується один раз, навіть якщо його ID повторюється або він містить цілий граф.
Для порожнього масиву лічильники й тривалість нульові, `fractionCompleted`
дорівнює 1, а обробник не викликається.

Обробник виконується синхронно на черзі імпортера. Швидко повертайте керування,
оновлюйте UI на `MainActor` і не чекайте всередині обробника завершення іншої
операції цього імпортера. У `duration` входить час попередніх викликів обробника.
Очікування в черзі та поточний виклик обробника не враховуються. Якщо порція
завершилася помилкою або її скасовано, повідомлення про неї не буде.
Попередні знімки й збережені дані залишаються дійсними.

### Як імпортер рахує зміни

`writeReporting` використовує той самий цикл порцій, що й `write`. Лише цей
метод запускає монотонний годинник на черзі контексту й синхронно слухає
`didSaveObjectIDsNotification` від цього контексту. Зі сповіщення залишаються
тільки кількості ID. Спостерігач знімається при кожному виході з операції.
Додаткових запитів до сховища немає.

Після `reset` до підсумку входять усі вхідні значення завершеної порції,
навіть якщо зміни були відсутні. Лічильники об’єктів охоплюють увесь граф,
включно з каскадними видаленнями, про які повідомила Core Data. Оновлення
одного об’єкта у двох збереженнях рахується двічі. Помилка перериває виклик
без повернення часткового результату.

Обидва варіанти `writeReporting` використовують один накопичувач на виклик.
Після скидання контексту імпортер синхронно передає незмінний знімок
обробнику `progress`, якщо його задано. Обробник виконується поза блокуванням
лічильників. Імпортер зберігає тільки останній знімок і повертає його без
повторного вимірювання часу. Порожній масив не запускає спостереження й
не породжує повідомлень.

## Identity, lookup і пам'ять

Пакет і тести компілюються в режимі Swift 6. Дескриптор ідентичності
відповідає `Sendable` і зберігає два рядки та безпечний для передачі ключовий
шлях. Дескриптор можна передавати між чергами. Сам об’єкт Core Data залишається
на черзі свого контексту.

`insert` перевіряє клас, який визначила модель, до реєстрації нового об’єкта.
Якщо мапер перехопить `unexpectedEntityType`, попередні зміни в поточній
порції залишаться в контексті й зайвий запис не з’явиться.

Entity зі стабільною глобальною identity має обов'язковий атрибут, відповідний
Core Data uniqueness constraint і `CoreDataEntityIdentity`. `existing(ids:)`
пакетно шукає записи та повертає тільки знайдені. `upsert(ids:)` додатково створює
відсутні та задає identity; `upsert(_:id:identifiedBy:update:)` оновлює scalar
fields у вхідному порядку. Для повторних ID останній DTO перемагає. `upsert`
не видаляє rows, пропущені у payload.

`CoreDataEntityIdentity` описує **один** persistence-атрибут. Для глобального
lookup за двома складниками mapper створює стабільний однозначний складений ID
в одному атрибуті. Багатопольовий uniqueness constraint сам по собі не розширює
API пошуку `CoreDataStorage`.

`batchSize` importer-а обмежує кількість root DTO у commit; `fetchChunkSize`
storage окремо обмежує розмір `IN` predicate. Обидва за замовчуванням дорівнюють
500. Вони не обмежують великий граф одного parent чи розмір уже декодованої
масиву DTO. Для наскрізного обмеження пам'яті потрібні server pages або
порційний decoder. `prefetching` задавайте для relationships, які mapper читатиме;
наявність fault queries перевіряйте profiling.

## Ownership і snapshots

| Identity / ownership | Matching | Відсутній child у повному snapshot |
|---|---|---|
| Global, shared | Batch `upsert` | Розірвати зв'язок; row залишається |
| Global/composite, owned | Batch `upsert` | `deleteSurplusOwned` для children цього parent |
| Parent-scoped, owned | `reconcileOwned` серед children цього parent | Видалити |
| Без стабільного ID, owned | Явне зіставлення за позицією або бізнес-ключем | Видалити |

`reconcileOwned` працює лише з уже завантаженими дітьми **одного** parent. Він
перевіряє повторні ID, перевикористовує наявні Entity та видаляє surplus;
`update` мусить задавати ID новій дитині. `deleteSurplusOwned` і reconciliation
застосовують лише до owned children повного snapshot. Для partial payload
mapper окремо визначає merge semantics. `replace` і `replaceUnordered` змінюють
membership, але не видаляють Entity. Relationship helpers перевіряють context
та стан об'єктів; `CoreDataStorage.ordered` перевіряє тип елементів.

Mapper спочатку готує identities усіх roots і залежностей, а потім з'єднує граф
через локальні lookup dictionaries. Fetch усередині mapping/update/relationship
loop не допускається. Для повторних повних snapshots одного root mapper має
визначити актуальний DTO **до** поділу на порції. Importer не знає identity DTO,
новизну server snapshots або політику видалення root.

Delete rules, inverse relationships і uniqueness constraints визначає модель
застосунку. Для parent → owned зазвичай використовують `Cascade`, для parent →
shared — `Nullify`; видалення parent і вилучення child із snapshot є різними
операціями. Детальні приклади — у [CORE_GUIDE.md](CORE_GUIDE.uk.md).

## Кілька importer-ів

Починайте з одного спільного importer-а для repositories, які пишуть у той самий
store або перетинаються за root/shared identities чи relationships. API requests
і decoding можуть іти паралельно; mapping на одному importer-і серіалізований.
Один importer не обирає новішу із суперечливих серверних відповідей — це правило
визначає застосунок.

Для незалежних груп запису можна створити окремі private contexts і importer-и.
Незалежність визначають за фактичними scalar fields, shared IDs, relationships
та owned children, а не за назвами endpoints. Між contexts не передають
`NSManagedObject`; коли потрібно, використовують permanent object ID або
повторне читання у context одержувача. Merge policy і uniqueness constraints
не визначають правильну серверну версію. Перед паралельними записами потрібні
тести цілісності графа та вимірювання на реальному навантаженні.

## Корисні джерела

- [Core Data performance](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/CoreData/Performance.html)
- [Core Data concurrency](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/CoreData/Concurrency.html)
- [Core Data uniqueness constraints](https://developer.apple.com/documentation/coredata/configuring-entities)
- [Core Data merge policy](https://developer.apple.com/documentation/coredata/nsmergebypropertyobjecttrumpmergepolicy)
