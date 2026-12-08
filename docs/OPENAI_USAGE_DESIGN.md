# Separar Codex y la API de OpenAI

Especificación técnica y guía para Codex. Fuentes oficiales contrastadas el **2026-12-08**.
Este documento describe decisiones de diseño y criterios de aceptación; no certifica por sí
solo que una compilación, una cuenta real o una prueba manual hayan sido verificadas.

## Objetivo y alcance

El monitor debe responder a cuatro preguntas distintas: cuánto margen queda en las ventanas
de Codex, qué créditos informa Codex, cuánta actividad y coste registra la organización API,
y dónde consultar su saldo. No existe una conversión fiable entre esos cuatro conceptos.

La ampliación mantiene la consulta local de Codex y añade un proveedor API opcional. El
proveedor API consulta datos administrativos; no ejecuta modelos ni consume créditos con
peticiones de inferencia. El saldo API se presenta como una capacidad no disponible para
sincronización automática y ofrece acceso a Billing. No se estiman recargas, créditos,
caducidades ni saldo a partir del gasto.

### Qué puede obtenerse oficialmente

| Concepto | Fuente | Presentación propuesta |
| --- | --- | --- |
| Límites de Codex | `codex app-server`, `account/rateLimits/read` [1] | Porcentaje disponible por ventana y siguiente reinicio |
| Créditos informados por Codex | `credits` del bucket correspondiente [1, 2] | Cifra o estado; sin símbolo monetario inventado |
| Actividad API | `GET /v1/organization/usage/completions` [3] | Tokens de entrada/salida y solicitudes de Responses y Chat Completions |
| Coste API | `GET /v1/organization/costs` [4] | Coste informado del mes de toda la organización, por moneda |
| Saldo y grants API | Billing de la organización [5, 6] | «Consultar en OpenAI Billing» |

La búsqueda en la referencia pública no ha encontrado un endpoint documentado de saldo
prepago o grants. Esta es una limitación de la integración comprobada en la fecha indicada,
no una afirmación de que OpenAI nunca vaya a ofrecerlo. No usar endpoints internos del
dashboard, cookies de navegador o rutas de facturación descubiertas por ingeniería inversa.

Los costes no equivalen necesariamente al cargo efectivo después de aplicar créditos.
ChatGPT y API tienen facturación separada; los créditos promocionales API pertenecen a la
organización vinculada. Tampoco aumentan por sí mismos las ventanas de Codex. [7, 8]

## Diseño por archivos

| Archivo | Responsabilidad |
| --- | --- |
| `Sources/CodexProvider.swift` | Ejecutar el cliente local y entregar la respuesta al parser; sin leer tokens OAuth directamente |
| `Sources/CodexRateLimits.swift` | Decodificar buckets, ventanas, créditos y estados de Codex con compatibilidad de versiones |
| `Sources/OpenAIAPIProvider.swift` | HTTP de lectura, período UTC, paginación, agregación decimal y errores sanitizados |
| `Sources/OpenAIAPISettings.swift` | Clave en Keychain y metadatos de configuración sin secretos |
| `Sources/OpenAIAPIMenu.swift` | Controlador de API: activación, interfaz, cadencia, datos en memoria y salida `--print` |
| `Sources/MenuBarApp.swift` | Integración de la sección API sin mezclarla con las barras de límites |
| `Tests/` y `test.sh` | Pruebas con fixtures y transporte simulado; sin claves ni acceso a cuentas reales |
| `README.md` | Configuración, fuentes, alcance y limitaciones para quien instala la app |

Los contratos de la API deben ser independientes de `UsageWindow`: un coste en USD no es un
porcentaje de cuota y no puede participar en `tightest`. La API tampoco debe intervenir en la
selección del límite de Codex que aparece en la barra superior.

## Codex: conservar el significado de cada dato

La documentación distingue la vista legacy `rateLimits` y el mapa `rateLimitsByLimitId`.
`usedPercent` corresponde a una ventana; `resetsAt` está en segundos Unix. Los créditos
devueltos pertenecen al ámbito ChatGPT/workspace, no a la organización API. [1]

Decisiones del parser:

- Preferir el bucket `codex` cuando exista. Mantener el fallback legacy cuando sea inequívoco.
- Mostrar los demás buckets con su identidad; no escoger silenciosamente otro bucket como
  si fuera Codex.
- Distinguir créditos ausentes, cero, disponibles sin cifra e ilimitados. No deducir saldo a
  partir de un porcentaje o de `hasCredits`.
- El esquema `CreditsSnapshot` contiene `hasCredits`, `unlimited` y `balance` como cadena
  opcional; no especifica una moneda. Convertir cifras válidas con `Decimal` y etiquetarlas
  como créditos, sin añadir `$`. [2]
- Los reinicios ganados (`rateLimitResetCredits`) son otra prestación, no dinero ni saldo
  API. La ampliación no los consume y no envía avisos por correo.
- Rechazar cifras no finitas, booleanos disfrazados de números y respuestas estructuralmente
  inválidas. Un dato desconocido no es cero.

## API: período, alcance y agregación

El contrato de entrada del núcleo es `fetch(adminKey:organizationID:now:)`. Inyectar `now` y
el transporte permite probarlo sin reloj real ni red. El intervalo se fija una sola vez por
actualización: desde el primer día del mes a las 00:00 UTC hasta el instante de captura.
El dashboard usa UTC; los datos recientes pueden aparecer con retraso. [5]

Las dos consultas comparten ese intervalo. Los endpoints aceptan inicio inclusivo y final
exclusivo en segundos Unix. Para esta vista se eligen buckets diarios. Uso admite hasta 31
buckets diarios por página; costes hasta 180. Ambos tienen 7 por defecto: pedir una página
sin paginar podría ocultar buena parte del mes. [3, 4]

Reglas de implementación:

1. Construir URLs con `URLComponents` y mantener dominio, rutas y método GET fijos. El ID de
   organización es un metadato de alcance, no una credencial ni una URL.
2. Seguir `next_page` mientras `has_more` lo requiera, conservando el intervalo y los filtros.
   Detectar cursor ausente o repetido, imponer un límite de páginas y cancelar ante error.
3. Publicar un resultado solo cuando termine la consulta completa de esa métrica. Si termina
   costes pero falla actividad, conservar el resultado de costes e identificar el fallo de
   actividad; no convertir la parte incompleta en un total.
4. Acumular importes con `Decimal`, separados por `amount.currency`; aceptar correcciones
   negativas. No convertir a EUR con tipos de cambio supuestos ni formatear el vacío como
   una cifra monetaria verificada.
5. Sumar entrada y salida por separado. Los tokens cacheados ya están incluidos en entrada;
   mostrarlos, si existen, como subconjunto, sin volver a sumarlos. [3]
6. Etiquetar el alcance de actividad como «Responses y Chat Completions». Otros endpoints de
   uso cubren imágenes, embeddings, audio y otras capacidades; incorporarlos exige métricas
   con sus unidades correspondientes. [9]
7. El coste representa lo que informa la organización para el intervalo y puede incluir
   conceptos que no estén en esos tokens. No estimar costes multiplicando tokens por una
   tabla de precios ni exigir que ambas cifras sean equivalentes.

## Credenciales y límites de confianza

Los ejemplos oficiales de Usage y Costs emplean una **Admin API key**. Las claves de proyecto,
las sesiones de ChatGPT y las credenciales de Codex no son intercambiables. OpenAI recomienda
mantener credenciales administrativas en servicios de confianza y las claves de aplicaciones
distribuidas en el backend. [3, 4, 10, 11]

El modo local de este proyecto es una decisión explícita para una persona que controla su
Mac y aporta su propia clave. Keychain reduce la exposición accidental, pero no protege
frente a todos los ataques a un proceso o equipo comprometido. No prometer que una Admin
API key tiene permisos exclusivamente de lectura: que el monitor solo envíe GET no reduce
automáticamente los permisos de la credencial.

La compilación actual usa firma ad hoc, sin perfil de aprovisionamiento. Para conservar esa
instalación se elige el llavero local basado en archivos y sus controles de acceso del sistema.
Apple indica que `kSecAttrAccessible` requiere Data Protection Keychain o sincronización;
poner `WhenUnlockedThisDeviceOnly` en una consulta convencional no ofrece esa protección.
Data Protection usa grupos de acceso respaldados por firma y aprovisionamiento. [12, 13]
Por tanto, esta versión no afirma que la clave esté ligada al hardware, que quede inaccesible
al bloquear la pantalla o que no pueda migrarse con una copia del llavero. La ACL predeterminada
confía en la aplicación que crea el elemento; otras aplicaciones pueden provocar un aviso de
autorización del sistema, que el usuario debe revisar. [14]

### Requisitos del modo local

- La API está desactivada hasta que el usuario la configure. No buscar claves en variables
  de entorno, historial de shell, archivos de Codex o carpetas de otros programas.
- Usar un campo seguro para introducir la clave; nunca un argumento de proceso, URL,
  portapapeles de diagnóstico, ejemplo de README o fixture.
- Guardarla mediante Security/Keychain en el llavero local, con sincronización desactivada y
  sin ampliar los permisos de acceso del sistema a todas las aplicaciones. No guardar la
  clave en `UserDefaults`; allí solo pueden ir preferencias y metadatos no secretos. Las
  copias de seguridad y el acceso local al llavero forman parte del riesgo residual.
- No rellenar de nuevo el campo mostrando la clave existente. Sustituirla o eliminarla desde
  ajustes; borrar también datos antiguos al cambiar organización o quitar configuración.
- No incluir secretos en errores, logs, trazas, instantáneas de prueba ni salida `--print`.
  Los cuerpos HTTP y mensajes arbitrarios del servidor no deben mostrarse directamente.
- Usar `URLSessionConfiguration.ephemeral`, sin cookies ni caché persistente; rechazar
  redirecciones de solicitudes autenticadas y mantener la validación TLS del sistema.
- No permitir un host personalizado al que se envíe la clave administrativa. Las únicas
  peticiones con esa clave van a las dos rutas oficiales de `api.openai.com`.
- Los enlaces a Usage y Billing abren el navegador sin añadir tokens ni cabeceras; la persona
  debe comprobar la organización seleccionada allí.

Para un equipo, un servicio alojado o una distribución gestionada, la evolución recomendada
es un backend propio autenticado que guarde la Admin API key y entregue únicamente agregados
autorizados. Debe resolver identidad, alcance, permisos y aislamiento entre usuarios antes de
conectarse a clientes. Esta ampliación no despliega ese backend ni incluye una clave compartida.

## Actualización, errores y estados visibles

La API tiene su propia cadencia de **15 minutos**. Abrir el menú repetidamente no debe provocar
consultas duplicadas. Debe respetarse `Retry-After`, tanto si contiene segundos como una fecha
HTTP, y evitar ciclos inmediatos tras 429 o fallos de red. La UI permanece disponible durante
las consultas.

El último resultado válido puede conservarse en memoria. Si falla una actualización, debe
seguir mostrando su período y fecha reales, acompañado de «datos anteriores» o el error de
esa métrica. No reutilizar un resultado del mes anterior bajo el título del mes nuevo. Un
cambio de configuración debe invalidar el resultado de cualquier petición aún en vuelo.

| Estado | Resultado esperado |
| --- | --- |
| Sin configurar | Explicación breve y enlaces a los dashboards; ninguna petición API |
| Actualizando por primera vez | Indicador de carga; sin cero ficticio |
| Respuesta completa sin actividad | Cero de actividad informado para ese alcance y período |
| Campo o respuesta inválida | Métrica no disponible; nunca éxito aparente |
| HTTP 401 | Indicar que debe revisar o sustituir la clave |
| HTTP 403 | Indicar falta de permiso o incompatibilidad de la organización |
| HTTP 429 | Espera controlada; conservar datos anteriores con su fecha |
| Sin red o error de servidor | Error breve sin cuerpo de respuesta; conservar datos anteriores |
| Saldo API | «Consultar en OpenAI Billing», con independencia de que costes funcione |

## Instrucciones concretas para Codex

El siguiente encargo sirve para revisar o continuar esta ampliación. Antes de crear archivos,
inspecciona la rama: si ya existen, corrige sobre la implementación actual sin duplicarla.

```text
Trabaja en Mac-AIUsageMonitor. Lee AGENTS.md si existe, README.md, docs/OPENAI_USAGE_DESIGN.md
y los proveedores actuales. Conserva el funcionamiento de Claude y la elección de límites
en la barra. Implementa o revisa la separación entre Codex y OpenAI API descrita aquí.

1. Sources/CodexProvider.swift y CodexRateLimits.swift:
   mantener app-server, separar ventanas y créditos, soportar el mapa de buckets y el
   fallback legacy inequívoco. Cero, ausente e ilimitado son distintos. No inventes moneda.

2. Sources/OpenAIAPIProvider.swift:
   fetch(adminKey:organizationID:now:) con transporte inyectable. Dos lecturas independientes
   a los endpoints oficiales, mismo mes UTC, paginación completa, importes Decimal y tokens
   sin duplicar caché. Los fallos de una métrica no deben invalidar la otra ni producir cero.
   URLs fijas HTTPS, sesión efímera, sin redirects y errores sanitizados. No llamar modelos.

3. Sources/OpenAIAPISettings.swift:
   configuración voluntaria y clave propia en Keychain local y sin sincronización,
   compatible con la firma ad hoc actual. No prometas protección
   ThisDeviceOnly ni añadas atributos de Data Protection sin firma/provisioning apropiados.
   UserDefaults solo para metadatos. Campo seguro para sustituir clave;
   acción de eliminación. No leer credenciales de otras aplicaciones ni variables heredadas.

4. Sources/OpenAIAPIMenu.swift y MenuBarApp.swift:
   sección API independiente; período, alcance y actualización visibles; coste y actividad
   separados; saldo enlazado a Billing. Refresco cada 15 min, espera Retry-After, caché solo
   en memoria, protección contra respuestas de configuraciones antiguas. --print debe
   mostrar el estado API configurado sin revelar claves, headers ni respuestas completas.

5. Tests/ y test.sh:
   fixtures sintéticas y transporte simulado. Verifica paginación, decimales, campos ausentes,
   errores parciales, UTC, estado obsoleto y aislamiento. Ninguna prueba requiere una clave
   real. Ejecuta las pruebas disponibles; en macOS, compila también con build.sh.

6. Actualiza README y este diseño si cambia el contrato. Describe las comprobaciones
   realizadas y lo que queda pendiente. No prometas sincronización de saldo ni Admin key
   de solo lectura. No publiques una release ni incluyas credenciales en commits.
```

## Validación antes de dar la mejora por terminada

Pruebas automatizadas a comprobar con datos sintéticos:

- [ ] Compatibilidad Codex legacy y multibucket; créditos cero, ausentes e ilimitados.
- [ ] Varias páginas y más de siete días; cursores repetidos o ausentes; fallo posterior a
      una primera página válida sin total parcial presentado como completo.
- [ ] Cifras decimales y monedas diferentes; entradas cacheadas sin suma duplicada.
- [ ] Mes UTC, cambio de año/mes, febrero y fecha local distinta de UTC.
- [ ] JSON inválido, campos requeridos ausentes, respuesta HTTP fallida, 401/403/429.
- [ ] Transporte sin red real, secretos ni dependencias de una cuenta.

Comandos en un Mac con Command Line Tools:

```bash
./test.sh
./build.sh
build/AIUsageMonitor.app/Contents/MacOS/AIUsageMonitor --print
open build/AIUsageMonitor.app
```

`--print` usa las cuentas locales ya configuradas. No lo ejecutes con credenciales personales
como parte de una prueba automatizada o CI; en un entorno limpio debe informar del estado
sin configurar. Su salida no debe contener secretos. `build.sh` requiere macOS/AppKit; una
comprobación de sintaxis o del núcleo en otro sistema no demuestra que la UI compile o funcione.

Checklist manual en macOS:

- [ ] Instalación limpia: API desactivada, Codex y Claude conservan sus estados independientes.
- [ ] Abrir/cancelar ajustes no activa la API ni modifica credenciales existentes.
- [ ] Configurar una clave sintética en un entorno de prueba confirma almacenamiento seguro,
      ausencia en preferencias y eliminación; no publicar su valor en capturas o logs.
- [ ] Error de acceso al Keychain no se oculta como clave ausente ni guarda configuración
      parcialmente aplicada.
- [ ] La app sigue respondiendo al abrir el menú, despertar el Mac y fallar la conexión.
- [ ] Actualizaciones y cambio de configuración no recuperan datos de la organización anterior.
- [ ] Billing y Usage abren solo páginas oficiales, sin autenticación añadida por la app.
- [ ] Ventanas, cantidades y estados largos siguen siendo legibles; saldo nunca aparece como
      cero o como un resto calculado de presupuesto.
- [ ] Revisar el diff antes de subirlo: no claves, volcados de respuesta, datos personales ni
      cambios ajenos al alcance.

La comparación opcional con una cuenta real corresponde a su propietario, fuera de CI y sin
compartir la clave. Debe usar la misma organización, intervalo UTC y alcance; los retrasos del
dashboard impiden exigir igualdad instantánea. Registrar por separado qué validaciones se
hicieron y cuáles quedaron pendientes.

## Fuentes oficiales

1. [Codex App Server, endpoints de cuenta y límites](https://learn.chatgpt.com/docs/app-server).
   La ruta histórica `https://developers.openai.com/codex/app-server` redirige a esta guía.
2. [Esquema CreditsSnapshot del repositorio oficial openai/codex](https://github.com/openai/codex/blob/main/codex-rs/app-server-protocol/schema/typescript/v2/CreditsSnapshot.ts).
3. [Referencia de Usage: Completions](https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage/methods/completions).
4. [Referencia de Costs](https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage/methods/costs).
5. [Reviewing API usage and costs](https://help.openai.com/en/articles/10478918-reviewing-api-usage-and-costs).
6. [Setting up and managing prepaid API billing](https://help.openai.com/en/articles/8264644-setting-up-and-managing-prepaid-api-billing).
7. [Managing billing for ChatGPT and the API platform](https://help.openai.com/en/articles/9039756-managing-billing-for-chatgpt-and-the-api-platform).
8. [API credits benefit for eligible ChatGPT subscriptions](https://help.openai.com/en/articles/20001626-api-credits-benefit-for-eligible-chatgpt-subscriptions).
9. [Referencia de familias de Usage API](https://developers.openai.com/api/reference/typescript/resources/admin/subresources/organization/subresources/usage).
10. [Admin APIs](https://developers.openai.com/api/docs/guides/admin-apis) y
    [API keys and service accounts](https://developers.openai.com/api/docs/guides/api-keys).
11. [Best practices for API key safety](https://help.openai.com/en/articles/5112595-best-practices-for-api-key-safety).
12. [Apple: kSecAttrAccessible](https://developer.apple.com/documentation/security/ksecattraccessible).
13. [Apple TN3137: On Mac keychain APIs and implementations](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains).
14. [Apple: SecAccessCreate](https://developer.apple.com/documentation/security/secaccesscreate(_:_:_:)).

Las decisiones sobre Keychain, caché, redirecciones, estructura de archivos e interfaz son
criterios de este proyecto derivados del riesgo y de los contratos anteriores; no equivalen
a una certificación o recomendación oficial específica para esta aplicación.
