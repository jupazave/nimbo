# Nimbo

App de la barra de menú de macOS que muestra si tus sesiones de **Google Cloud** (`gcloud auth login`), **AWS** (`aws login` / `aws sso login`) y **Heroku** (`heroku login`) siguen vivas, y te deja volver a iniciar sesión sin abrir la terminal.

## Qué hace

- **Ícono en la barra de menú** (sigue el color del resto de la barra: blanco en barra oscura)
  - Nube sólida con check: todas las sesiones están activas
  - Nube tenue: alguna sesión expiró o no hay sesión (gcloud o un perfil de AWS)
  - Nube tenue con `!`: no se pudo verificar (sin red, CLI no instalado, etc.)
- **Revisa** al abrir la app, cada 5 minutos y cuando la Mac despierta.
- **Notificación** cuando una sesión pasa de activa a expirada. Si le das clic, inicia el login de esa sesión.
- **Menú**
  - Cuenta y proyecto activos, y el estado de Application Default Credentials (ADC)
  - *Iniciar sesión*: corre `gcloud auth login` y abre tu navegador (⌘L)
  - *Iniciar sesión + actualizar ADC*: `gcloud auth login --update-adc`
  - *Solo ADC*: `gcloud auth application-default login`
  - *Cancelar login* si cerraste el navegador sin terminar
  - **AWS**: cada perfil de `aws configure list-profiles` con su estado (`aws sts get-caller-identity`) y la identidad. *Iniciar sesión* usa `aws sso login` si el perfil tiene SSO y `aws login` si no (⇧⌘L)
  - **Heroku**: cuenta de `heroku auth:whoami` y *Iniciar sesión* con `heroku login` (⌥⌘L). Los tokens de Heroku duran 30 días
  - *Verificar ahora* (⌘R)
  - *Monitorear*: elige qué nubes revisar (Google Cloud, AWS, Heroku). Se guarda por Mac
  - *Cambiar cuenta*, si tienes varias en `gcloud auth list`
  - *Abrir al iniciar sesión en la Mac*

## Compilar e instalar

Necesitas Xcode o las Command Line Tools (Swift 6), y `gcloud`, `aws` y/o `heroku`. Si no encuentra `aws` o `heroku`, su sección no aparece.

```bash
./scripts/build-app.sh --install
```

Esto compila, arma `build/Nimbo.app`, lo copia a `~/Applications` y lo abre. Sin `--install` solo compila.

Para que arranque sola, activa **Abrir al iniciar sesión en la Mac** en el menú.

## Elegir qué nubes monitorear

Por defecto revisa Google Cloud, AWS y Heroku. Desde el menú **Monitorear** puedes apagar las que no uses en esa Mac; las apagadas no se revisan, no salen en el menú ni afectan el ícono. También se puede configurar desde la terminal (antes de abrir la app, o reiníciala después):

```bash
defaults write io.github.jupazave.nimbo enabledProviders -array aws heroku          # solo AWS y Heroku
defaults write io.github.jupazave.nimbo enabledProviders -array gcloud aws heroku   # todas
defaults delete io.github.jupazave.nimbo enabledProviders                    # volver al default
```

## Depurar

```bash
"build/Nimbo.app/Contents/MacOS/Nimbo" --check
```

Imprime el estado detectado y sale.

## Notas

- Los perfiles de AWS que nunca tuvieron credenciales (solo región) se muestran, pero no ponen el ícono en rojo.
- gcloud, aws y heroku se ejecutan con `zsh -l`, así que usa el mismo PATH que tu terminal. Además se agregan `/opt/homebrew/bin`, `/usr/local/bin` y `~/google-cloud-sdk/bin`.
- La app nunca guarda ni muestra tokens. Solo revisa el código de salida de las CLIs.
