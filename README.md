# Luz Local

App de iPhone (SwiftUI, iOS 16+) que acha sozinho as lâmpadas Xiaomi na rede Wi‑Fi, mostra o IP e liga, desliga e muda o brilho, tudo direto pela rede de casa, sem passar pela nuvem.

## O que ele faz

- **Procura automática:** manda um "hello" miIO para cada endereço da sua rede. Todo aparelho Xiaomi Wi‑Fi responde, e o app mostra o **IP** e o **ID** dele.
- **Atualiza o IP:** se o roteador trocar o IP da lâmpada, o app corrige na próxima busca (ela é identificada pelo ID).
- **Liga, desliga e muda o brilho**, testando três protocolos:
  1. **Yeelight LAN** (porta 55443): não precisa de token, mas só funciona se o "Controle LAN" estiver ativado;
  2. **miIO clássico** (`set_power`, `set_bright`);
  3. **MIoT** (`set_properties`), usado pelas lâmpadas Mi mais novas.
- Mostra o **modelo** da lâmpada (ex.: `yeelink.light.mono1`) quando o token está certo.

## O token (importante para a "Lâmpada LED Inteligente Mi")

As lâmpadas Mi só aceitam comandos com o **token** delas, uma chave de 32 caracteres que fica guardada na sua conta Xiaomi. Para pegar:

1. No PC, baixe o **Xiaomi Cloud Tokens Extractor** (projeto aberto no GitHub, de PiotrMachowski) e rode o `token_extractor.exe`.
2. Entre com a sua conta Mi Home. O login é feito por você, direto no programa.
3. Ele lista os seus aparelhos com **NAME, ID, IP, TOKEN e MODEL**. Copie o TOKEN da lâmpada.
4. No app, toque na lâmpada encontrada, confira se o **ID** é o mesmo e cole o token.

> Se você resetar a lâmpada e parear de novo no Mi Home, o token muda e você precisa pegar o novo.

## Compilar no Codemagic (sem Mac)

1. Crie um repositório no GitHub (pode ser privado) e envie esta pasta para ele.
2. No [codemagic.io](https://codemagic.io): **Add application** → GitHub → escolha o repositório. Ele lê o `codemagic.yaml` sozinho.
3. Clique em **Start new build** e escolha o workflow **iOS (IPA para Sideloadly)**.
4. No fim (cerca de 5 minutos), baixe o artefato **LuzLocal.ipa**.

O `.ipa` sai **sem assinatura**, de propósito: assim não precisa de conta de desenvolvedor paga.

## Instalar no iPhone (pelo Windows)

1. Instale o **Sideloadly** (sideloadly.io) e o **iTunes** (versão do site da Apple, não a da Microsoft Store).
2. Ligue o iPhone no PC pelo cabo e toque em "Confiar".
3. No Sideloadly, arraste o `LuzLocal.ipa`, coloque o seu Apple ID e clique em **Start**.
4. No iPhone:
   - **Ajustes → Privacidade e Segurança → Modo de Desenvolvedor**: ative e reinicie;
   - **Ajustes → Geral → VPN e Gerenciamento de Dispositivos**: confie no seu Apple ID.
5. Abra o app e toque em **Permitir** quando ele pedir acesso à **rede local**. Depois puxe a lista para baixo para procurar de novo.

Com Apple ID grátis, o app vale **7 dias**. Depois é só reinstalar pelo Sideloadly; os dados não se perdem.

## Estrutura

```
LuzLocal/
  Views.swift                 telas (início, adicionar, detalhe, editar)
  LampStore.swift             lista de lâmpadas, busca, comandos, salvamento
  Network/NetUtils.swift      sockets UDP/TCP, IP do iPhone, erros
  Network/Miio.swift          protocolo miIO (AES + MD5) e busca na rede
  Network/LampController.swift  Yeelight LAN, miIO e MIoT
project.yml                   gera o projeto Xcode (XcodeGen)
codemagic.yaml                build na nuvem
```

## Limitações

- A busca usa **unicast** (um pacote por IP) em vez de broadcast, porque o iOS bloqueia broadcast e multicast sem uma permissão especial da Apple. Por isso ela varre só o /24 do iPhone (ex.: 192.168.0.1–254).
- O iPhone precisa estar no **mesmo Wi‑Fi** da lâmpada. Fora de casa o app não controla nada.
- Por enquanto só liga, desliga e muda o brilho. Cor e temperatura não estão implementadas.
