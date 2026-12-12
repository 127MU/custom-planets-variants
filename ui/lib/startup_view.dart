import 'package:flutter/material.dart';

class StartupView extends StatelessWidget {
  const StartupView({super.key});

  @override
  Widget build(BuildContext context) {
    final english =
        WidgetsBinding.instance.platformDispatcher.locale.languageCode != 'zh';
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xff17675f),
        fontFamily: 'Microsoft YaHei UI',
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xff17675f),
        brightness: Brightness.dark,
        fontFamily: 'Microsoft YaHei UI',
      ),
      home: Scaffold(
        body: Center(
          child: Builder(
            builder: (context) {
              final theme = Theme.of(context);
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.public_rounded,
                    size: 40,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    english ? 'Custom Planets & Variants' : '自定义星球和变种',
                    style: theme.textTheme.titleLarge,
                  ),
                  const SizedBox(height: 18),
                  SizedBox(
                    width: 200,
                    child: LinearProgressIndicator(
                      value: MediaQuery.disableAnimationsOf(context) ? 0 : null,
                      semanticsLabel: english ? 'Loading' : '正在加载',
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
