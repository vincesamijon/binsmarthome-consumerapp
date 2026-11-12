// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:appliancesuser/delivery_rate.dart';
import 'package:appliancesuser/store_app.dart';

void main() {
  test('uses the selected municipality effective delivery rate', () {
    final rate = EffectiveDeliveryRate.forMunicipality([
      {
        'municipality': 'Calape',
        'original_delivery_fee': 40,
        'delivery_fee': 40,
        'has_active_promotion': false,
      },
      {
        'municipality': 'Loon',
        'original_delivery_fee': 60,
        'delivery_fee': 45,
        'has_active_promotion': true,
        'promotion_type': 'percentage',
        'promotion_percentage': 25,
      },
    ], ' loon ');

    expect(rate.municipality, 'Loon');
    expect(rate.originalDeliveryFee, 60);
    expect(rate.deliveryFee, 45);
    expect(rate.promotionLabel, '25% off delivery');
  });

  test('active promotion is included in checkout and payment amount', () {
    final rate = EffectiveDeliveryRate.forMunicipality([
      {
        'municipality': 'Loon',
        'original_delivery_fee': 60,
        'delivery_fee': 45,
        'has_active_promotion': true,
        'promotion_type': 'percentage',
        'promotion_percentage': 25,
      },
    ], 'Loon');
    final amount = rate.checkoutAmount(1000);

    expect(amount.deliveryFee, 45);
    expect(amount.total, 1045);
    expect(
      amount.matchesPaymentResponse(amount: 1045, deliveryFee: 45),
      isTrue,
    );
    expect(
      amount.matchesPaymentResponse(amount: 1060, deliveryFee: 60),
      isFalse,
    );
  });

  test('shows free shipping from the effective rate view', () {
    final rate = EffectiveDeliveryRate.forMunicipality([
      {
        'municipality': 'Tubigon',
        'original_delivery_fee': 60,
        'delivery_fee': 0,
        'has_active_promotion': true,
        'promotion_fee': 0,
        'promotion_type': 'free',
      },
    ], 'Tubigon');

    expect(rate.deliveryFee, 0);
    expect(rate.promotionLabel, 'Free shipping');
  });

  test('expired promotions use the view fee and do not show a promotion', () {
    final rate = EffectiveDeliveryRate.forMunicipality([
      {
        'municipality': 'Clarin',
        'original_delivery_fee': 70,
        'delivery_fee': 70,
        'has_active_promotion': false,
        'promotion_fee': null,
        'promotion_type': null,
        'promotion_percentage': null,
      },
    ], 'Clarin');

    expect(rate.deliveryFee, 70);
    expect(rate.hasActivePromotion, isFalse);
    expect(rate.promotionLabel, isEmpty);
    expect(rate.checkoutAmount(1000).total, 1070);
  });

  test('municipality changes select that municipality effective fee', () {
    final rows = [
      {
        'municipality': 'Loon',
        'original_delivery_fee': 60,
        'delivery_fee': 30,
        'has_active_promotion': true,
        'promotion_type': 'percentage',
        'promotion_percentage': 50,
      },
      {
        'municipality': 'Tubigon',
        'original_delivery_fee': 60,
        'delivery_fee': 60,
        'has_active_promotion': false,
      },
    ];

    expect(EffectiveDeliveryRate.forMunicipality(rows, 'Loon').deliveryFee, 30);
    expect(
      EffectiveDeliveryRate.forMunicipality(rows, 'Tubigon').deliveryFee,
      60,
    );
  });

  test('order snapshot stores the effective fee and checkout total', () {
    final rate = EffectiveDeliveryRate.forMunicipality([
      {
        'municipality': 'Loon',
        'original_delivery_fee': 60,
        'delivery_fee': 45,
        'has_active_promotion': true,
        'promotion_type': 'percentage',
        'promotion_percentage': 25,
      },
    ], 'Loon');

    expect(rate.checkoutAmount(1000).orderSnapshot('Loon'), {
      'delivery_municipality': 'Loon',
      'delivery_fee': 45,
      'total_amount': 1045,
    });
  });

  test('formats prices with comma thousands separators', () {
    expect(formatPrice(8990), 'PHP 8,990.00');
    expect(formatPrice('1234567.8'), 'PHP 1,234,567.80');
  });

  test('filters notifications by category while preserving their order', () {
    final notifications = <Map<String, dynamic>>[
      {'id': 'announcement-1', 'notification_type': 'announcement'},
      {'id': 'order-1', 'notification_type': 'order'},
      {'id': 'announcement-2', 'notification_type': 'announcement'},
    ];

    expect(
      filterNotificationsByCategory(notifications, NotificationCategory.all),
      notifications,
    );
    expect(
      filterNotificationsByCategory(
        notifications,
        NotificationCategory.announcements,
      ).map((notification) => notification['id']),
      ['announcement-1', 'announcement-2'],
    );
    expect(
      filterNotificationsByCategory(
        notifications,
        NotificationCategory.orderUpdates,
      ).map((notification) => notification['id']),
      ['order-1'],
    );
  });

  test('uses active product discount and falls back to the regular price', () {
    final discountedProduct = Product({
      'id': 'discounted',
      'price': 100,
      'active_discount_sale_price': 80,
      'active_discount_original_price': 100,
    });
    final regularProduct = Product({'id': 'regular', 'price': 100});

    expect(discountedProduct.price, 80);
    expect(discountedProduct.regularPrice, 100);
    expect(discountedProduct.discountPercentage, 20);
    expect(regularProduct.price, 100);
    expect(regularProduct.hasDiscount, isFalse);
  });

  test('matches sale notifications to the most specific product name', () {
    final washer = Product({'id': 'washer', 'model': 'Washer'});
    final washerPro = Product({'id': 'washer-pro', 'model': 'Washer Pro'});

    expect(
      findSaleNotificationProduct(
        {
          'notification_type': 'announcement',
          'title': 'Weekend Sale',
          'body': 'Save now on the Washer Pro!',
        },
        [washer, washerPro],
      ),
      same(washerPro),
    );
    expect(
      findSaleNotificationProduct(
        {
          'notification_type': 'announcement',
          'title': 'Store update',
          'body': 'The Washer is available now.',
        },
        [washer],
      ),
      isNull,
    );
  });

  test('product detail content uses the product metadata', () {
    final product = Product({
      'model': 'Refrigerator',
      'image_url': 'main.jpg',
      'gallery_images': ['main.jpg', 'inside.jpg'],
      'key_features': [
        {'label': 'Inverter cooling', 'value': 'Yes'},
        'Energy efficient',
      ],
      'specifications': {'capacity': '8.2 cu. ft.', 'Cooling Type': 'Inverter'},
    });

    expect(product.images, ['main.jpg', 'inside.jpg']);
    expect(
      product.keyFeatures.map((feature) => [feature.label, feature.value]),
      [
        ['Inverter cooling', 'Yes'],
        ['Energy efficient', ''],
      ],
    );
    expect(
      product.specifications.map(
        (specification) => [specification.label, specification.value],
      ),
      [
        ['Capacity', '8.2 cu. ft.'],
        ['Cooling Type', 'Inverter'],
      ],
    );
  });

  test('review customer names are masked without revealing their length', () {
    expect(maskReviewCustomerName('John Smith'), 'j********h');
    expect(maskReviewCustomerName('A'), 'a********');
    expect(maskReviewCustomerName('  '), 'Customer');
  });

  test('product inquiry includes a formatted product card payload', () {
    final product = Product({
      'model': 'Washer',
      'category': 'Laundry',
      'description': 'Front-load washer',
      'image_url': 'https://example.com/washer.jpg',
      'price': 1000,
      'active_discount_sale_price': 850,
      'active_discount_original_price': 1000,
      'stock': 2,
    });

    final message = productInquiryMessage(product);
    expect(
      message,
      'Product inquiry\n'
      'Model: Washer\n'
      'Category: Laundry\n'
      'Price: PHP 850.00\n'
      'Image: https://example.com/washer.jpg',
    );
    expect(productInquiryImageUrl(message), 'https://example.com/washer.jpg');
    expect(
      productInquiryDisplayText(message),
      'Product inquiry\n'
      'Model: Washer\n'
      'Category: Laundry\n'
      'Price: PHP 850.00',
    );
  });

  test('product inquiry handles a product without an image', () {
    final product = Product({'model': 'Washer', 'price': 100, 'stock': 1});

    expect(
      productInquiryMessage(product),
      'Product inquiry\n'
      'Model: Washer\n'
      'Category: Not specified\n'
      'Price: PHP 100.00',
    );
    expect(productInquiryImageUrl('Image: javascript:alert(1)'), isNull);
  });

  testWidgets('product details use the selected theme colors', (tester) async {
    const primary = Color(0xFF704786);
    final theme = ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: primary),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: ProductDetailsPage(
          product: Product({
            'model': 'Refrigerator',
            'price': 100,
            'stock': 1,
            'average_rating': 5,
            'review_count': 1,
          }, soldCount: 1234),
        ),
      ),
    );

    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    expect(appBar.backgroundColor, theme.colorScheme.primary);
    expect(appBar.foregroundColor, theme.colorScheme.onPrimary);
    expect(find.byKey(const ValueKey('product-image-frame')), findsOneWidget);
    expect(find.text('BinSmart Home'), findsOneWidget);
    expect(find.text('APPLIANCE STORE'), findsOneWidget);
    expect(find.byType(ClipPath), findsNWidgets(2));
    expect(
      find.byKey(const ValueKey('product-image-brand-panel')),
      findsOneWidget,
    );
    final logoFilter = tester.widget<ColorFiltered>(
      find.descendant(
        of: find.byKey(const ValueKey('product-image-brand-logo')),
        matching: find.byType(ColorFiltered),
      ),
    );
    expect(
      logoFilter.colorFilter,
      const ColorFilter.mode(Color(0xFFD9E0E6), BlendMode.srcIn),
    );
    final frameRect = tester.getRect(
      find.byKey(const ValueKey('product-image-frame')),
    );
    final brandHeaderRect = tester.getRect(
      find.byKey(const ValueKey('product-image-brand-header')),
    );
    expect(brandHeaderRect.left, greaterThan(frameRect.left));
    expect(brandHeaderRect.top, greaterThan(frameRect.top));
    expect(brandHeaderRect.right, lessThan(frameRect.right));
    expect(brandHeaderRect.bottom, lessThan(frameRect.bottom));
    expect(
      tester.widget<Text>(find.text('PHP 100.00')).style?.color,
      theme.colorScheme.primary,
    );
    expect(
      tester.widget<Icon>(find.byIcon(Icons.star_rounded).first).color,
      theme.colorScheme.secondary,
    );
    expect(find.text('1,234 sold'), findsOneWidget);
  });

  testWidgets('product details expose add-to-cart and buy-now actions', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);

    final product = Product({
      'id': 'washer',
      'model': 'Washer',
      'price': 100,
      'stock': 2,
    });
    var addedToCart = false;
    var buyNowSelected = false;
    var messageSelected = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => openProductDetails(
                context,
                product,
                onAdd: () => addedToCart = true,
                onBuyNow: () => buyNowSelected = true,
                onMessage: () => messageSelected = true,
              ),
              child: const Text('Open product'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open product'));
    await tester.pumpAndSettle();
    expect(find.byType(ProductDetailsPage), findsOneWidget);
    expect(find.text('Product details'), findsOneWidget);
    expect(find.text('Washer'), findsOneWidget);
    final imageBounds = tester.getRect(find.byType(AspectRatio).first);
    expect(imageBounds.width, greaterThan(350));
    expect(
      imageBounds.top,
      lessThan(tester.getTopLeft(find.text('Washer')).dy),
    );
    expect(
      tester.getSize(find.byType(LayoutBuilder).first).height,
      greaterThan(500),
    );
    expect(find.byTooltip('Add to cart'), findsOneWidget);
    expect(find.byTooltip('Message about product'), findsOneWidget);
    expect(find.text('Buy Now'), findsOneWidget);
    expect(find.textContaining('sold'), findsNothing);
    expect(find.textContaining('Sale price'), findsNothing);

    await tester.ensureVisible(find.byTooltip('Add to cart'));
    await tester.tap(find.byTooltip('Add to cart'));
    await tester.pumpAndSettle();
    expect(addedToCart, isTrue);
    expect(buyNowSelected, isFalse);
    expect(find.byType(ProductDetailsPage), findsOneWidget);

    final messageButton = tester.getTopLeft(
      find.byTooltip('Message about product'),
    );
    final cartButton = tester.getTopLeft(find.byTooltip('Add to cart'));
    expect(messageButton.dx, lessThan(cartButton.dx));
    expect(messageSelected, isFalse);

    await tester.ensureVisible(find.text('Buy Now'));
    await tester.tap(find.text('Buy Now'));
    await tester.pumpAndSettle();
    expect(buyNowSelected, isTrue);
    expect(find.byType(ProductDetailsPage), findsOneWidget);
  });

  testWidgets('canceling Buy Now keeps the product details page open', (
    tester,
  ) async {
    late BuildContext storeContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            storeContext = context;
            return Scaffold(
              body: TextButton(
                onPressed: () => openProductDetails(
                  context,
                  Product({'model': 'Washer', 'price': 100, 'stock': 1}),
                  onBuyNow: () => showDialog<void>(
                    context: storeContext,
                    builder: (dialogContext) => AlertDialog(
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.of(dialogContext).pop(),
                          child: const Text('Cancel'),
                        ),
                      ],
                    ),
                  ),
                ),
                child: const Text('Open product'),
              ),
            );
          },
        ),
      ),
    );

    await tester.tap(find.text('Open product'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Buy Now'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.byType(ProductDetailsPage), findsOneWidget);
    expect(find.text('Washer'), findsOneWidget);
  });

  testWidgets('tapping a product card opens the details page', (tester) async {
    final product = Product({
      'id': 'washer',
      'model': 'Washer',
      'description': 'A quiet washer for everyday laundry.',
      'price': 100,
      'stock': 2,
      'key_features': ['Inverter motor'],
      'specifications': {'Capacity': '8.2 cu. ft.'},
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 360,
              height: 440,
              child: ProductTile(
                product: product,
                onAdd: () {},
                onBuyNow: () {},
                imageHeight: 160,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.textContaining('Washer'));
    await tester.pumpAndSettle();

    expect(find.byType(ProductDetailsPage), findsOneWidget);
    expect(
      tester
          .widget<ProductDetailsPage>(find.byType(ProductDetailsPage))
          .product,
      same(product),
    );
  });

  testWidgets('ended sale notification shows a message instead of product', (
    tester,
  ) async {
    final product = Product({
      'id': 'washer',
      'model': 'Washer',
      'price': 100,
      'stock': 2,
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => openSaleNotificationProduct(context, product),
              child: const Text('Open sale'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open sale'));
    await tester.pumpAndSettle();

    expect(find.text('Discount ended'), findsOneWidget);
    expect(
      find.text(
        'Sorry, this discount has already ended. Stay updated for more sales!',
      ),
      findsOneWidget,
    );
    expect(find.text('Add to cart'), findsNothing);
    expect(find.text('Buy now'), findsNothing);
  });

  testWidgets('active sale notification still opens product details', (
    tester,
  ) async {
    final product = Product({
      'id': 'washer',
      'model': 'Washer',
      'price': 100,
      'active_discount_sale_price': 80,
      'active_discount_original_price': 100,
      'stock': 2,
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => openSaleNotificationProduct(
                context,
                product,
                onAdd: () {},
                onBuyNow: () {},
              ),
              child: const Text('Open sale'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open sale'));
    await tester.pumpAndSettle();

    expect(find.byTooltip('Add to cart'), findsOneWidget);
    expect(find.text('Buy Now'), findsOneWidget);
    expect(find.text('Discount ended'), findsNothing);
  });

  test('validates and normalizes Philippine mobile numbers', () {
    expect(isValidPhilippineMobileNumber('0917 123 4567'), isTrue);
    expect(isValidPhilippineMobileNumber('+63 917 123 4567'), isTrue);
    expect(isValidPhilippineMobileNumber('9171234567'), isTrue);
    expect(isValidPhilippineMobileNumber('0917 123 456'), isFalse);
    expect(normalizePhilippineMobileNumber('0917 123 4567'), '+639171234567');
    expect(
      normalizePhilippineMobileNumber('+63 917 123 4567'),
      '+639171234567',
    );
  });

  test('detects expired sessions before realtime streams are opened', () {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    expect(isSessionExpired(null), isTrue);
    expect(isSessionExpired(now + 120), isFalse);
    expect(isSessionExpired(now - 5), isTrue);
  });

  testWidgets('welcome screen stays for ten seconds without fake progress', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: WelcomeScreen()));
    await tester.pump(const Duration(milliseconds: 450));

    expect(find.text('BinSmart Home'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byIcon(Icons.home_work_rounded), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 9549));
    expect(find.text('BinSmart Home'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('product cards fit while adding to cart on different screens', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final products = List.generate(
      6,
      (index) => Product({
        'id': index,
        'model': 'Appliance model with a longer name $index',
        'description':
            'A detailed product description that may wrap on smaller screens.',
        'price': 5495,
        'stock': index.isEven ? 4 : 0,
        'average_rating': 5,
        'review_count': 1,
      }),
    );

    for (final textScale in [1.0, 1.4]) {
      for (final width in [320.0, 375.0, 480.0, 800.0]) {
        tester.view
          ..physicalSize = Size(width, 800)
          ..devicePixelRatio = 1;
        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
              child: Scaffold(
                body: ProductsView(
                  products: Future.value(products),
                  onAdd: (_) {},
                  onBuyNow: (_) {},
                  onRefresh: () async {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.takeException(),
          isNull,
          reason: 'Width: $width, text scale: $textScale',
        );
        if (width == 375 && textScale == 1.0) {
          final firstTile = tester.getRect(find.byType(ProductTile).first);
          final buyNowLabel = tester.getRect(find.text('Buy now').first);
          expect(
            firstTile.bottom - buyNowLabel.bottom,
            lessThanOrEqualTo(48),
            reason:
                'Mobile product cards should not leave excess space below '
                'the buy button',
          );
        }

        await tester.tap(find.byTooltip('Add to cart').first);
        await tester.pump(const Duration(milliseconds: 500));
        expect(
          tester.takeException(),
          isNull,
          reason:
              'Add-to-cart animation at width $width, text scale $textScale',
        );
        await tester.pumpAndSettle();
      }
    }
  });

  testWidgets('product card separates add-to-cart and buy-now actions', (
    tester,
  ) async {
    var addedToCart = false;
    var buyNowSelected = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProductsView(
            products: Future.value([
              Product({
                'id': 'one',
                'model': 'Washer',
                'price': 100,
                'stock': 4,
              }),
            ]),
            onAdd: (_) => addedToCart = true,
            onBuyNow: (_) => buyNowSelected = true,
            onRefresh: () async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Add to cart'));
    expect(addedToCart, isTrue);
    expect(buyNowSelected, isFalse);
  });

  testWidgets('product card shows sale, original price, and discount badge', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view
      ..physicalSize = const Size(900, 800)
      ..devicePixelRatio = 1;
    var buyNowSelected = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProductsView(
            products: Future.value([
              Product({
                'id': 'discounted',
                'model': 'Washer',
                'price': 100,
                'active_discount_sale_price': 80,
                'active_discount_original_price': 100,
                'stock': 4,
              }),
            ]),
            onAdd: (_) {},
            onBuyNow: (_) => buyNowSelected = true,
            onRefresh: () async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('PHP 80.00'), findsOneWidget);
    expect(find.text('PHP 100.00'), findsOneWidget);
    expect(find.text('-20%'), findsOneWidget);
    final originalPrice = tester.widget<Text>(find.text('PHP 100.00'));
    expect(originalPrice.style?.decoration, TextDecoration.lineThrough);
    expect(find.text('4 left'), findsOneWidget);
    expect(find.text('0 sold'), findsOneWidget);

    await tester.tap(find.text('Buy now'));
    expect(buyNowSelected, isTrue);
  });

  testWidgets('category buttons show matching category icons', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProductsView(
            products: Future.value([
              Product({
                'id': 'kitchen',
                'model': 'Toaster',
                'category': 'Kitchen Appliances',
                'price': 100,
                'stock': 4,
              }),
              Product({
                'id': 'cooling',
                'model': 'Air conditioner',
                'category': 'Air Conditioning',
                'price': 200,
                'stock': 2,
              }),
            ]),
            onAdd: (_) {},
            onBuyNow: (_) {},
            onRefresh: () async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.microwave_rounded), findsOneWidget);
    expect(find.byIcon(Icons.ac_unit_rounded), findsOneWidget);
    expect(find.text('Kitchen Appliances'), findsOneWidget);

    final categoryChip = find.byKey(
      const ValueKey('category-bounce-Kitchen Appliances'),
    );
    expect(categoryChip, findsOneWidget);
    await tester.tap(find.text('Kitchen Appliances'));
    await tester.pumpAndSettle();
    expect(find.text('Air conditioner'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('category-icon-hit-target-Kitchen Appliances')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('Kitchen Appliances')), findsWidgets);
    expect(find.text('Air conditioner'), findsNothing);
  });

  testWidgets('login screen shows required customer entry point', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: AuthPage()));

    expect(find.text('Sign In'), findsOneWidget);
    expect(find.text('Log In'), findsOneWidget);
    expect(find.text('Remember me'), findsOneWidget);
    expect(find.text('Forgot password?'), findsOneWidget);
    expect(find.text('New here? Create an account'), findsOneWidget);
  });

  testWidgets('wide login shows the branded split-screen layout', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 768);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const MaterialApp(home: AuthPage()));

    expect(find.text('Welcome Back,'), findsOneWidget);
    expect(find.text('Sign In'), findsOneWidget);
    expect(find.text('Trusted\nService'), findsOneWidget);
    final brandLogo = find.byWidgetPredicate(
      (widget) =>
          widget is Image &&
          widget.image is AssetImage &&
          (widget.image as AssetImage).assetName ==
              'assets/images/binsmart_symbol.png',
    );
    expect(tester.getSize(brandLogo).width, 60);
    expect(tester.getSize(find.byType(Card).first).height, lessThan(560));
    expect(
      tester.getSize(find.byKey(const ValueKey('auth-card'))).width,
      lessThanOrEqualTo(480),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('sign-up transition keeps the brand feature row in place', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 768);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const MaterialApp(home: AuthPage()));

    final featureCircle = find.byIcon(Icons.verified_user_outlined);
    final initialCircleRect = tester.getRect(featureCircle);
    await tester.tap(find.text('New here? Create an account'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    expect(find.text('Set up your home essentials account.'), findsOneWidget);
    expect(tester.getRect(featureCircle).center, initialCircleRect.center);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact login places the brand bubble above the form', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const MaterialApp(home: AuthPage()));

    final brandRect = tester.getRect(
      find.byKey(const ValueKey('mobile-auth-brand-bubble')),
    );
    final cardRect = tester.getRect(find.byKey(const ValueKey('auth-card')));

    expect(brandRect.top, lessThan(cardRect.top));
    expect(brandRect.left, closeTo(cardRect.left, 1));
    expect(brandRect.width, closeTo(cardRect.width, 1));
    expect(brandRect.center.dx, closeTo(cardRect.center.dx, 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('login brand bubble matches the centered form width', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(620, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const MaterialApp(home: AuthPage()));

    final brandRect = tester.getRect(
      find.byKey(const ValueKey('mobile-auth-brand-bubble')),
    );
    final cardRect = tester.getRect(find.byKey(const ValueKey('auth-card')));

    expect(brandRect.width, closeTo(cardRect.width, 1));
    expect(brandRect.center.dx, closeTo(cardRect.center.dx, 1));
    expect(brandRect.center.dx, closeTo(tester.view.physicalSize.width / 2, 1));
    final brandLogo = find.byWidgetPredicate(
      (widget) =>
          widget is Image &&
          widget.image is AssetImage &&
          (widget.image as AssetImage).assetName ==
              'assets/images/binsmart_symbol.png',
    );
    expect(tester.getSize(brandLogo).width, 48);
    expect(tester.takeException(), isNull);
  });

  testWidgets('auth brand and account icons follow the active theme', (
    tester,
  ) async {
    final colorScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF7A2EA8),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.from(colorScheme: colorScheme, useMaterial3: true),
        home: const AuthPage(),
      ),
    );

    final logoIcons = tester.widgetList<Icon>(
      find.byIcon(Icons.home_work_rounded),
    );
    expect(logoIcons, hasLength(1));
    expect(
      logoIcons.every((icon) => icon.color == colorScheme.onPrimaryContainer),
      isTrue,
    );

    await tester.tap(find.text('New here? Create an account'));
    await tester.pumpAndSettle();
    final accountIcons = tester.widgetList<Icon>(
      find.byIcon(Icons.badge_outlined),
    );
    expect(accountIcons, hasLength(3));
    expect(
      accountIcons.every((icon) => icon.color == colorScheme.primary),
      isTrue,
    );
  });

  testWidgets('empty cart shows robot artwork and browse action', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view
      ..physicalSize = const Size(420, 900)
      ..devicePixelRatio = 1;
    var browsed = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CartView(
            cart: const [],
            loading: false,
            onBrowse: () => browsed = true,
            onManageAddresses: () {},
            onCheckout: (_) {},
            onRemove: (_) {},
            onIncrease: (_) {},
            onDecrease: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Your cart is waiting'), findsOneWidget);
    expect(find.byKey(const ValueKey('empty-cart-robot')), findsOneWidget);
    expect(find.text('Delivery made easy'), findsOneWidget);
    expect(find.text('Why shop with BinSmart Home?'), findsOneWidget);
    expect(find.text('Explore appliances'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Explore appliances'));
    expect(browsed, isTrue);
  });

  testWidgets('cart checkout includes only selected appliances', (
    tester,
  ) async {
    final cart = [
      CartEntry(
        Product({'id': 'one', 'model': 'Washer', 'price': 100, 'stock': 4}),
      ),
      CartEntry(
        Product({'id': 'two', 'model': 'Fan', 'price': 50, 'stock': 4}),
      ),
    ];
    List<CartEntry>? checkedOutItems;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CartView(
            cart: cart,
            loading: false,
            onBrowse: () {},
            onCheckout: (items) => checkedOutItems = items,
            onRemove: (_) {},
            onIncrease: (_) {},
            onDecrease: (_) {},
          ),
        ),
      ),
    );

    cart.add(
      CartEntry(
        Product({'id': 'three', 'model': 'Toaster', 'price': 25, 'stock': 4}),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CartView(
            cart: cart,
            loading: false,
            onBrowse: () {},
            onCheckout: (items) => checkedOutItems = items,
            onRemove: (_) {},
            onIncrease: (_) {},
            onDecrease: (_) {},
          ),
        ),
      ),
    );

    expect(
      find.textContaining('Select the appliances you want to check out'),
      findsOneWidget,
    );
    expect(find.text('Deselect all'), findsOneWidget);
    expect(find.text('Selected subtotal (3)'), findsOneWidget);

    final toasterSelection = find.byKey(
      const ValueKey('cart-item-selection-three'),
    );
    await tester.drag(find.byType(ListView), const Offset(0, -500));
    await tester.pumpAndSettle();
    await tester.tap(toasterSelection);
    await tester.pump();
    expect(find.text('Selected subtotal (2)'), findsOneWidget);
    expect(find.text('Proceed to checkout (2)'), findsOneWidget);

    final checkoutButton = find.text('Proceed to checkout (2)');
    await tester.ensureVisible(checkoutButton);
    await tester.tap(checkoutButton);

    expect(checkedOutItems, hasLength(2));
    expect(
      checkedOutItems!.map((entry) => entry.product.name),
      containsAll(['Washer', 'Fan']),
    );
    expect(
      checkedOutItems!.any((entry) => entry.product.name == 'Toaster'),
      isFalse,
    );
  });
}
