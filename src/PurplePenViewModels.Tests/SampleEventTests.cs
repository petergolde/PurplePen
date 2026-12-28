// SampleEventTests.cs
//
// Tests that the bundled sample event can't be saved from the main window: the Save and Save As
// commands are disabled while it is open, and enabled for any other event.

using System.Runtime.CompilerServices;
using Microsoft.Extensions.DependencyInjection;
using NUnit.Framework;
using PurplePen;
using PurplePen.Graphics2D;
using PurplePen.MapModel;
using PurplePen.ViewModels;

namespace PurplePenViewModels.Tests
{
    /// <summary>
    /// Tests the enabled state of the Save and Save As commands for the sample event and for
    /// ordinary events.
    /// </summary>
    [TestFixture, NonParallelizable]
    public class SampleEventTests
    {
        /// <summary>
        /// Ignores requests for an idle update; the tests call UpdateStateOnIdle themselves.
        /// </summary>
        private class NoIdleService : IApplicationIdleService
        {
            public void QueueIdleEvent() { }
        }

        private IServiceProvider? previousServiceProvider;
        private UserSettings? previousUserSettings;
        private ServiceProvider serviceProvider = null!;
        private MainWindowViewModel viewModel = null!;
        private Controller controller = null!;

        /// <summary>
        /// Registers the services needed to load and lay out an event, and creates a main window
        /// ViewModel connected to a controller.
        /// </summary>
        [SetUp]
        public void Initialize()
        {
            ServiceCollection services = new ServiceCollection();
            services.AddSingleton<IGraphicsBitmapLoader, SkiaBitmapGraphicsLoader>();
            services.AddSingleton<IBitmapGraphicsTargetProvider, SkiaBitmapGraphicsTargetProvider>();
            services.AddSingleton<IFontLoader>(SkiaFontLoader.Instance);
            services.AddSingleton<ITextMetrics, Skia_TextMetrics>();
            services.AddSingleton<IFileLoaderProvider, SkiaFileLoaderProvider>();
            services.AddSingleton<IApplicationIdleService, NoIdleService>();
            serviceProvider = services.BuildServiceProvider();

            previousServiceProvider = Services.ServiceProvider;
            Services.RegisterServiceProvider(serviceProvider);

            // Default settings, in memory only: UserSettings.Initialize isn't called, so there is no
            // settings file to read or write.
            previousUserSettings = UserSettings.Current;
            UserSettings.Current = new UserSettings();

            viewModel = new MainWindowViewModel();
            controller = new Controller(viewModel);
        }

        /// <summary>
        /// Disposes the controller and restores the previously registered services.
        /// </summary>
        [TearDown]
        public void Cleanup()
        {
            controller?.Dispose();
            UserSettings.Current = previousUserSettings;
            Services.RegisterServiceProvider(previousServiceProvider);
            serviceProvider.Dispose();
        }

        /// <summary>
        /// Gets the path of the sample event in the source tree, which is the one that ships with
        /// Purple Pen.
        /// </summary>
        /// <param name="thisFile">Filled in by the compiler with the path of this source file.</param>
        /// <returns>The full path of the sample event.</returns>
        private static string GetSampleEventFile([CallerFilePath] string thisFile = "")
        {
            return Path.GetFullPath(Path.Combine(Path.GetDirectoryName(thisFile)!, "..", "..", "doc", "userdocs", "Sample", "Sample Event.ppen"));
        }

        /// <summary>
        /// Save and Save As are both disabled when the sample event is open.
        /// </summary>
        [Test]
        public async Task SaveCommandsDisabledForSampleEvent()
        {
            Assert.That(await controller.LoadSampleEvent(GetSampleEventFile()), Is.True);
            viewModel.UpdateStateOnIdle();

            Assert.That(viewModel.SaveCommand.CanExecute(null), Is.False);
            Assert.That(viewModel.SaveAsCommand.CanExecute(null), Is.False);
        }

        /// <summary>
        /// Save and Save As are both enabled when the same file is opened as an ordinary event, and
        /// the commands announce the change so that menus and buttons update.
        /// </summary>
        [Test]
        public async Task SaveCommandsEnabledForOrdinaryEvent()
        {
            int saveChanged = 0, saveAsChanged = 0;
            viewModel.SaveCommand.CanExecuteChanged += (sender, e) => ++saveChanged;
            viewModel.SaveAsCommand.CanExecuteChanged += (sender, e) => ++saveAsChanged;

            Assert.That(await controller.LoadInitialFile(GetSampleEventFile(), false), Is.True);
            viewModel.UpdateStateOnIdle();

            Assert.That(viewModel.SaveCommand.CanExecute(null), Is.True);
            Assert.That(viewModel.SaveAsCommand.CanExecute(null), Is.True);
            Assert.That(saveChanged, Is.EqualTo(1));
            Assert.That(saveAsChanged, Is.EqualTo(1));
        }
    }
}
